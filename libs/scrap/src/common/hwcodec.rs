use crate::{
    codec::{base_bitrate, codec_thread_num, enable_hwcodec_option, EncoderApi, EncoderCfg},
    convert::*,
    CodecFormat, EncodeInput, ImageFormat, ImageRgb, Pixfmt, HW_STRIDE_ALIGN,
};
use base::message_proto::{EncodedVideoFrame, EncodedVideoFrames, VideoFrame};
use hbb_common::{
    anyhow::{anyhow, bail, Context},
    bytes::Bytes,
    log,
    serde_derive::{Deserialize, Serialize},
    serde_json, ResultType,
};
use hwcodec::{
    common::{
        DataFormat, HwcodecErrno,
        Quality::{self, *},
        RateControl::{self, *},
    },
    ffmpeg::AVPixelFormat,
    ffmpeg_ram::{
        decode::{DecodeContext, DecodeFrame, Decoder},
        encode::{EncodeContext, EncodeFrame, Encoder},
        ffmpeg_linesize_offset_length, CodecInfo,
    },
};

#[cfg(all(test, windows, feature = "vram"))]
mod tests;
#[cfg(target_os = "android")]
mod android_mediacodec;
#[cfg(target_os = "android")]
use android_mediacodec::AndroidMediaCodec;

const DEFAULT_PIXFMT: AVPixelFormat = AVPixelFormat::AV_PIX_FMT_NV12;
pub const DEFAULT_FPS: i32 = 30;
const DEFAULT_GOP: i32 = i32::MAX;
const DEFAULT_HW_QUALITY: Quality = Quality_Default;
pub const ERR_HEVC_POC: i32 = HwcodecErrno::HWCODEC_ERR_HEVC_COULD_NOT_FIND_POC as i32;

crate::generate_call_macro!(call_yuv, false);

#[cfg(not(target_os = "android"))]
lazy_static::lazy_static! {
    static ref CONFIG: std::sync::Arc<std::sync::Mutex<Option<HwCodecConfig>>> = Default::default();
    static ref CONFIG_SET_BY_IPC: std::sync::Arc<std::sync::Mutex<bool>> = Default::default();
}

#[derive(Debug, Clone)]
pub struct HwRamEncoderConfig {
    pub name: String,
    pub mc_name: Option<String>,
    pub width: usize,
    pub height: usize,
    pub quality: f32,
    pub keyframe_interval: Option<usize>,
}

pub struct HwRamEncoder {
    encoder: Encoder,
    pub format: DataFormat,
    pub pixfmt: AVPixelFormat,
    bitrate: u32, //kbs
    fps: u32,
    config: HwRamEncoderConfig,
}

impl EncoderApi for HwRamEncoder {
    fn new(cfg: EncoderCfg, _i444: bool) -> ResultType<Self>
    where
        Self: Sized,
    {
        match cfg {
            EncoderCfg::HWRAM(config) => {
                let rc = Self::rate_control(&config);
                let init_fps: u32 = if cfg!(target_os = "android") {
                    DEFAULT_FPS as u32
                } else {
                    60
                };
                let mut bitrate = Self::bitrate_for_fps(
                    &config.name,
                    config.width,
                    config.height,
                    config.quality,
                    init_fps,
                );
                bitrate = Self::check_bitrate_range(&config, bitrate);
                let gop = config.keyframe_interval.unwrap_or(DEFAULT_GOP as _) as i32;
                let ctx = EncodeContext {
                    name: config.name.clone(),
                    mc_name: config.mc_name.clone(),
                    width: config.width as _,
                    height: config.height as _,
                    pixfmt: DEFAULT_PIXFMT,
                    align: HW_STRIDE_ALIGN as _,
                    kbs: bitrate as i32,
                    fps: init_fps as i32,
                    gop,
                    quality: DEFAULT_HW_QUALITY,
                    rc,
                    q: -1,
                    thread_count: codec_thread_num(16) as _, // ffmpeg's thread_count is used for cpu
                };
                let format = match Encoder::format_from_name(config.name.clone()) {
                    Ok(format) => format,
                    Err(_) => {
                        return Err(anyhow!(format!(
                            "failed to get format from name:{}",
                            config.name
                        )))
                    }
                };
                match Encoder::new(ctx.clone()) {
                    Ok(encoder) => Ok(HwRamEncoder {
                        encoder,
                        format,
                        pixfmt: ctx.pixfmt,
                        bitrate,
                        fps: init_fps,
                        config,
                    }),
                    Err(_) => Err(anyhow!(format!("Failed to create encoder"))),
                }
            }
            _ => Err(anyhow!("encoder type mismatch")),
        }
    }

    fn encode_to_message(&mut self, input: EncodeInput, ms: i64) -> ResultType<VideoFrame> {
        let mut vf = VideoFrame::new();
        let mut frames = Vec::new();
        for frame in self
            .encode(input.yuv()?, ms)
            .with_context(|| "Failed to encode")?
        {
            frames.push(EncodedVideoFrame {
                data: Bytes::from(frame.data),
                pts: frame.pts,
                key: frame.key == 1,
                ..Default::default()
            });
        }
        if frames.len() > 0 {
            let frames = EncodedVideoFrames {
                frames: frames.into(),
                ..Default::default()
            };
            match self.format {
                DataFormat::H264 => vf.set_h264s(frames),
                DataFormat::H265 => vf.set_h265s(frames),
                _ => bail!("unsupported format: {:?}", self.format),
            }
            Ok(vf)
        } else {
            Err(anyhow!("no valid frame"))
        }
    }

    fn yuvfmt(&self) -> crate::EncodeYuvFormat {
        let pixfmt = if self.pixfmt == AVPixelFormat::AV_PIX_FMT_NV12 {
            Pixfmt::NV12
        } else {
            Pixfmt::I420
        };
        let stride = self
            .encoder
            .linesize
            .clone()
            .drain(..)
            .map(|i| i as usize)
            .collect();
        crate::EncodeYuvFormat {
            pixfmt,
            w: self.encoder.ctx.width as _,
            h: self.encoder.ctx.height as _,
            stride,
            u: self.encoder.offset[0] as _,
            v: if pixfmt == Pixfmt::NV12 {
                0
            } else {
                self.encoder.offset[1] as _
            },
        }
    }

    #[cfg(feature = "vram")]
    fn input_texture(&self) -> bool {
        false
    }

    fn set_quality(&mut self, ratio: f32) -> ResultType<()> {
        let mut bitrate = Self::bitrate_for_fps(
            &self.config.name,
            self.config.width,
            self.config.height,
            ratio,
            self.fps,
        );
        if bitrate > 0 {
            bitrate = Self::check_bitrate_range(&self.config, bitrate);
            self.encoder.set_bitrate(bitrate as _).ok();
            self.bitrate = bitrate;
        }
        self.config.quality = ratio;
        Ok(())
    }

    fn set_framerate(&mut self, fps: u32) {
        let fps = fps.clamp(1, 240);
        if fps == self.fps {
            return;
        }
        let prev_fps = self.fps;
        self.fps = fps;
        if prev_fps.abs_diff(fps) >= 5 || (prev_fps <= 30) != (fps <= 30) {
            let mut bitrate = Self::bitrate_for_fps(
                &self.config.name,
                self.config.width,
                self.config.height,
                self.config.quality,
                self.fps,
            );
            if bitrate > 0 {
                bitrate = Self::check_bitrate_range(&self.config, bitrate);
                if bitrate != self.bitrate && self.encoder.set_bitrate(bitrate as _).is_ok() {
                    self.bitrate = bitrate;
                }
            }
        }
    }

    fn bitrate(&self) -> u32 {
        self.bitrate
    }

    fn support_changing_quality(&self) -> bool {
        ["vaapi"].iter().all(|&x| !self.config.name.contains(x))
    }

    fn latency_free(&self) -> bool {
        ["mediacodec", "videotoolbox"]
            .iter()
            .all(|&x| !self.config.name.contains(x))
    }

    fn is_hardware(&self) -> bool {
        true
    }

    fn disable(&self) {
        HwCodecConfig::clear(false, true);
    }
}

impl HwRamEncoder {
    pub fn try_get(format: CodecFormat) -> Option<CodecInfo> {
        let mut info = None;
        let best = CodecInfo::prioritized(HwCodecConfig::get().ram_encode);
        match format {
            CodecFormat::H264 => {
                if let Some(v) = best.h264 {
                    info = Some(v);
                }
            }
            CodecFormat::H265 => {
                if let Some(v) = best.h265 {
                    info = Some(v);
                }
            }
            _ => {}
        }
        info
    }

    pub fn encode(&mut self, yuv: &[u8], ms: i64) -> ResultType<Vec<EncodeFrame>> {
        match self.encoder.encode(yuv, ms) {
            Ok(v) => {
                let mut data = Vec::<EncodeFrame>::new();
                data.append(v);
                Ok(data)
            }
            Err(code) => Err(anyhow!("RAM encode failed: {}", code)),
        }
    }

    fn rate_control(config: &HwRamEncoderConfig) -> RateControl {
        #[cfg(target_os = "android")]
        if config.name.contains("mediacodec") {
            return RC_VBR;
        }
        if config.name.contains("amf") {
            return RC_VBR;
        }
        RC_CBR
    }

    pub fn fps_bitrate_scale(fps: u32) -> f32 {
        if fps <= 30 {
            1.0
        } else {
            1.0 + (((fps - 30) as f32) / 90.0).min(1.0) * 0.35
        }
    }

    pub fn fps_bitrate_scale_for_ratio(fps: u32, ratio: f32) -> f32 {
        if ratio >= crate::codec::BR_BEST {
            if fps <= 30 {
                1.0
            } else {
                ((fps as f32) / 30.0).powf(0.66).min(2.5)
            }
        } else {
            let low_scale = Self::fps_bitrate_scale(fps);
            // Smoothly ramp from BR_SPEED (1.0) to 1.35 so Balanced (1.8) stays
            // crisp even when 16%-25% adaptive FEC lowers effective_ratio to ~1.44.
            let full_balanced_floor = crate::codec::BR_BALANCED * 0.75;
            if ratio <= crate::codec::BR_SPEED {
                low_scale
            } else {
                let high_scale = if fps <= 30 {
                    1.20
                } else {
                    (1.20 * ((fps as f32) / 30.0).powf(0.50)).min(2.4)
                };
                let t = ((ratio - crate::codec::BR_SPEED)
                    / (full_balanced_floor - crate::codec::BR_SPEED))
                    .clamp(0.0, 1.0);
                low_scale + (high_scale - low_scale) * t
            }
        }
    }

    pub fn bitrate_for_fps(
        name: &str,
        width: usize,
        height: usize,
        ratio: f32,
        fps: u32,
    ) -> u32 {
        (Self::bitrate(name, width, height, ratio) as f32
            * Self::fps_bitrate_scale_for_ratio(fps, ratio))
            .round() as u32
    }

    pub fn bitrate(name: &str, width: usize, height: usize, ratio: f32) -> u32 {
        Self::calc_bitrate(width, height, ratio, name.contains("h264"))
    }

    pub fn calc_bitrate(width: usize, height: usize, ratio: f32, h264: bool) -> u32 {
        let base = base_bitrate(width as _, height as _) as f32 * ratio;
        let threshold = 2000.0;
        let decay_rate = 0.001; // 1000 * 0.001 = 1
        let factor: f32 = if cfg!(target_os = "android") {
            // https://stackoverflow.com/questions/26110337/what-are-valid-bit-rates-to-set-for-mediacodec?rq=3
            if base > threshold {
                1.0 + 4.0 / (1.0 + (base - threshold) * decay_rate)
            } else {
                5.0
            }
        } else if h264 {
            if base > threshold {
                1.0 + 1.0 / (1.0 + (base - threshold) * decay_rate)
            } else {
                2.0
            }
        } else {
            if base > threshold {
                1.0 + 0.5 / (1.0 + (base - threshold) * decay_rate)
            } else {
                1.5
            }
        };
        (base * factor) as u32
    }

    pub fn check_bitrate_range(_config: &HwRamEncoderConfig, bitrate: u32) -> u32 {
        #[cfg(target_os = "android")]
        if _config.name.contains("mediacodec") {
            let info = crate::android::ffi::get_codec_info();
            if let Some(info) = info {
                if let Some(codec) = info
                    .codecs
                    .iter()
                    .find(|c| Some(c.name.clone()) == _config.mc_name && c.is_encoder)
                {
                    if codec.max_bitrate > codec.min_bitrate {
                        if bitrate > codec.max_bitrate {
                            return codec.max_bitrate;
                        }
                        if bitrate < codec.min_bitrate {
                            return codec.min_bitrate;
                        }
                    }
                }
            }
        }
        bitrate
    }
}

pub struct HwRamDecoder {
    decoder: Decoder,
    pub info: CodecInfo,
    #[cfg(target_os = "android")]
    android_codec_name: Option<String>,
    #[cfg(target_os = "android")]
    pending_android_codec: Option<String>,
    #[cfg(target_os = "android")]
    android_hw_restarts: u8,
    #[cfg(target_os = "android")]
    android_startup_packets: Vec<Vec<u8>>,
    #[cfg(target_os = "android")]
    android_codec: Option<AndroidMediaCodec>,
    #[cfg(target_os = "android")]
    pub(crate) android_surface: Option<crate::android::AndroidDecodeSurface>,
}

impl HwRamDecoder {
    pub(crate) fn is_hardware(&self) -> bool {
        #[cfg(target_os = "android")]
        return self.android_codec.as_ref().is_some_and(|codec| codec.started);
        #[cfg(not(target_os = "android"))]
        return self.info.hwdevice != hwcodec::ffmpeg::AVHWDeviceType::AV_HWDEVICE_TYPE_NONE;
    }

    #[cfg(target_os = "android")]
    pub(crate) fn is_buffering(&self) -> bool {
        self.is_hardware()
    }

    pub fn try_get(format: CodecFormat) -> Option<CodecInfo> {
        let mut info = None;
        let soft = CodecInfo::soft();
        match format {
            CodecFormat::H264 => {
                if let Some(v) = soft.h264 {
                    info = Some(v);
                }
            }
            CodecFormat::H265 => {
                if let Some(v) = soft.h265 {
                    info = Some(v);
                }
            }
            _ => {}
        }
        if enable_hwcodec_option() {
            let best = CodecInfo::prioritized(HwCodecConfig::get().ram_decode);
            match format {
                CodecFormat::H264 => {
                    if let Some(v) = best.h264 {
                        info = Some(v);
                    }
                }
                CodecFormat::H265 => {
                    if let Some(v) = best.h265 {
                        info = Some(v);
                    }
                }
                _ => {}
            }
        }
        info
    }

    pub fn new(format: CodecFormat) -> ResultType<Self> {
        let info = HwRamDecoder::try_get(format);
        log::info!("try create {info:?} ram decoder");
        let Some(info) = info else {
            bail!("unsupported format: {:?}", format);
        };
        #[cfg(target_os = "android")]
        let (info, pending_android_codec) = if info.name.ends_with("_mediacodec") {
            let soft = CodecInfo::soft();
            let fallback = match format {
                CodecFormat::H264 => soft.h264,
                CodecFormat::H265 => soft.h265,
                _ => None,
            };
            (fallback.context("Android software decoder unavailable")?, info.mc_name)
        } else {
            (info, None)
        };
        let ctx = DecodeContext {
            name: info.name.clone(),
            device_type: info.hwdevice.clone(),
            thread_count: codec_thread_num(16) as _,
        };
        match Decoder::new(ctx) {
            Ok(decoder) => Ok(HwRamDecoder {
                decoder,
                info,
                #[cfg(target_os = "android")]
                android_codec_name: pending_android_codec.clone(),
                #[cfg(target_os = "android")]
                pending_android_codec,
                #[cfg(target_os = "android")]
                android_hw_restarts: 0,
                #[cfg(target_os = "android")]
                android_startup_packets: Vec::new(),
                #[cfg(target_os = "android")]
                android_codec: None,
                #[cfg(target_os = "android")]
                android_surface: None,
            }),
            Err(_) => {
                HwCodecConfig::clear(false, false);
                Err(anyhow!(format!("Failed to create decoder")))
            }
        }
    }

    #[cfg(target_os = "android")]
    pub(crate) fn android_surface_texture_id(&self) -> Option<i64> {
        self.android_codec.as_ref()?.surface_texture_id()
    }

    #[cfg(target_os = "android")]
    pub(crate) fn sync_android_surface(
        &mut self,
        surface: Option<crate::android::AndroidDecodeSurface>,
    ) -> bool {
        let unchanged = match (&self.android_surface, &surface) {
            (Some(old), Some(new)) => old.same_window(new),
            (None, None) => true,
            _ => false,
        };
        if unchanged {
            return false;
        }
        self.android_surface = surface.clone();
        if surface.is_none() {
            if self
                .android_codec
                .as_ref()
                .is_some_and(|c| c.surface_texture_id().is_some())
            {
                log::info!("Android decode Surface destroyed; detaching direct output");
                self.android_codec = None;
                self.pending_android_codec = self.android_codec_name.clone();
                self.android_startup_packets.clear();
            }
            return false;
        }
        if self.android_codec_name.is_some()
            && (self.android_codec.is_some() || self.pending_android_codec.is_none())
        {
            log::info!("Android decode Surface ready; re-attaching hardware direct output");
            self.android_codec = None;
            self.pending_android_codec = self.android_codec_name.clone();
            self.android_hw_restarts = 0;
            self.android_startup_packets.clear();
            return true;
        }
        false
    }

    #[cfg(target_os = "android")]
    pub(crate) fn take_android_rendered_frames(&mut self) -> usize {
        self.android_codec
            .as_mut()
            .map_or(0, AndroidMediaCodec::take_rendered_count)
    }
    pub fn decode(&mut self, data: &[u8], _key: bool, rgb: &mut ImageRgb, i420: &mut Vec<u8>) -> ResultType<bool> {
        #[cfg(target_os = "android")]
        if let Some(codec) = self.android_codec.as_mut() {
            let was_started = codec.started;
            match codec.decode(data, rgb) {
                Ok(produced) if codec.started => {
                    if !was_started {
                        log::info!("Android hardware decoder produced its first frame");
                    }
                    return Ok(produced);
                }
                Ok(_) => {}
                Err(error) => {
                    self.android_codec = None;
                    if was_started && self.android_hw_restarts < 5 && self.android_codec_name.is_some() {
                        self.android_hw_restarts += 1;
                        log::warn!(
                            "Android hardware decoder failed ({error}); scheduling hardware re-open ({}/5)",
                            self.android_hw_restarts
                        );
                        self.pending_android_codec = self.android_codec_name.clone();
                        self.android_startup_packets.clear();
                    } else {
                        log::warn!("Android hardware decoder failed ({error}); using {}", self.info.name);
                    }
                }
            }
        }
        #[cfg(target_os = "android")]
        if self.pending_android_codec.is_some() {
            if _key {
                self.android_startup_packets.clear();
            }
            if self.android_startup_packets.len() >= 32
                || self.android_startup_packets.iter().map(Vec::len).sum::<usize>()
                    .saturating_add(data.len()) > 16 * 1024 * 1024
            {
                self.android_startup_packets.clear();
            } else if _key || !self.android_startup_packets.is_empty() {
                self.android_startup_packets.push(data.to_vec());
            }
        }
        match self.decoder.decode(data) {
            Ok(v) => {
                #[cfg(target_os = "android")]
                if let Some(frame) = v.first() {
                    if let Some((name, keyframe)) = self
                        .pending_android_codec
                        .as_ref()
                        .zip(self.android_startup_packets.first())
                    {
                        let hevc = self.info.format == DataFormat::H265;
                        let open = |surface| AndroidMediaCodec::new(
                            name, hevc,
                            frame.width, frame.height, keyframe, surface,
                        );
                        let result = match self.android_surface.clone() {
                            Some(surface) => open(Some(surface)).or_else(|error| {
                                log::warn!("Android direct video output unavailable: {error}; using pixel buffers");
                                open(None)
                            }),
                            None => open(None),
                        };
                        let packets = std::mem::take(&mut self.android_startup_packets);
                        match result {
                            Ok(Some(mut codec)) => {
                                let result = packets.iter().try_for_each(|packet| codec.decode(packet, rgb).map(|_| ()));
                                match result {
                                    Ok(()) => {
                                        log::info!("Opened Android hardware decoder {name} at {}x{}", frame.width, frame.height);
                                        let started = codec.started;
                                        if started {
                                            log::info!("Android hardware decoder produced its first frame");
                                        }
                                        self.android_codec = Some(codec);
                                        self.pending_android_codec = None;
                                        if started {
                                            return Ok(true);
                                        }
                                    }
                                    Err(error) => {
                                        log::warn!("Android hardware decoder rejected its startup frames ({error}); using {}", self.info.name);
                                    }
                                }
                                self.pending_android_codec = None;
                            }
                            Ok(None) => {}
                            Err(error) => {
                                log::warn!("Android hardware decoder initialization failed ({error}); using {}", self.info.name);
                                self.pending_android_codec = None;
                            }
                        }
                    }
                }
                Ok(v.last().is_some_and(|frame| HwRamDecoderImage { frame }.to_fmt(rgb, i420).is_ok()))
            }
            Err(e) => Err(anyhow!(e)),
        }
    }
}

pub struct HwRamDecoderImage<'a> {
    frame: &'a DecodeFrame,
}

impl HwRamDecoderImage<'_> {
    // rgb [in/out] fmt and stride must be set in ImageRgb
    pub fn to_fmt(&self, rgb: &mut ImageRgb, i420: &mut Vec<u8>) -> ResultType<()> {
        let frame = self.frame;
        let width = frame.width;
        let height = frame.height;
        rgb.w = width as _;
        rgb.h = height as _;
        let dst_align = rgb.align();
        let bytes_per_row = (rgb.w * 4 + dst_align - 1) & !(dst_align - 1);
        rgb.raw.resize(rgb.h * bytes_per_row, 0);
        match frame.pixfmt {
            AVPixelFormat::AV_PIX_FMT_NV12 => {
                // I420ToARGB is much faster than NV12ToARGB in tests on Windows
                if cfg!(windows) {
                    let Ok((linesize_i420, offset_i420, len_i420)) = ffmpeg_linesize_offset_length(
                        AVPixelFormat::AV_PIX_FMT_YUV420P,
                        width as _,
                        height as _,
                        HW_STRIDE_ALIGN,
                    ) else {
                        bail!("failed to get i420 linesize, offset, length");
                    };
                    i420.resize(len_i420 as _, 0);
                    let i420_offset_y = unsafe { i420.as_ptr().add(0) as _ };
                    let i420_offset_u = unsafe { i420.as_ptr().add(offset_i420[0] as _) as _ };
                    let i420_offset_v = unsafe { i420.as_ptr().add(offset_i420[1] as _) as _ };
                    call_yuv!(NV12ToI420(
                        frame.data[0].as_ptr(),
                        frame.linesize[0],
                        frame.data[1].as_ptr(),
                        frame.linesize[1],
                        i420_offset_y,
                        linesize_i420[0],
                        i420_offset_u,
                        linesize_i420[1],
                        i420_offset_v,
                        linesize_i420[2],
                        width,
                        height,
                    ));
                    let f = match rgb.fmt() {
                        ImageFormat::ARGB => I420ToARGB,
                        ImageFormat::ABGR => I420ToABGR,
                        _ => bail!("unsupported format: {:?} -> {:?}", frame.pixfmt, rgb.fmt()),
                    };
                    call_yuv!(f(
                        i420_offset_y,
                        linesize_i420[0],
                        i420_offset_u,
                        linesize_i420[1],
                        i420_offset_v,
                        linesize_i420[2],
                        rgb.raw.as_mut_ptr(),
                        bytes_per_row as _,
                        width,
                        height,
                    ));
                } else {
                    let f = match rgb.fmt() {
                        ImageFormat::ARGB => NV12ToARGB,
                        ImageFormat::ABGR => NV12ToABGR,
                        _ => bail!("unsupported format: {:?} -> {:?}", frame.pixfmt, rgb.fmt()),
                    };
                    call_yuv!(f(
                        frame.data[0].as_ptr(),
                        frame.linesize[0],
                        frame.data[1].as_ptr(),
                        frame.linesize[1],
                        rgb.raw.as_mut_ptr(),
                        bytes_per_row as _,
                        width,
                        height,
                    ));
                }
            }
            AVPixelFormat::AV_PIX_FMT_YUV420P => {
                let f = match rgb.fmt() {
                    ImageFormat::ARGB => I420ToARGB,
                    ImageFormat::ABGR => I420ToABGR,
                    _ => bail!("unsupported format: {:?} -> {:?}", frame.pixfmt, rgb.fmt()),
                };
                call_yuv!(f(
                    frame.data[0].as_ptr(),
                    frame.linesize[0],
                    frame.data[1].as_ptr(),
                    frame.linesize[1],
                    frame.data[2].as_ptr(),
                    frame.linesize[2],
                    rgb.raw.as_mut_ptr(),
                    bytes_per_row as _,
                    width,
                    height,
                ));
            }
        }
        Ok(())
    }
}

#[cfg(target_os = "android")]
fn get_mime_type(codec: DataFormat) -> &'static str {
    match codec {
        DataFormat::VP8 => "video/x-vnd.on2.vp8",
        DataFormat::VP9 => "video/x-vnd.on2.vp9",
        DataFormat::AV1 => "video/av01",
        DataFormat::H264 => "video/avc",
        DataFormat::H265 => "video/hevc",
    }
}

#[derive(Debug, Default, Serialize, Deserialize, Clone)]
pub struct HwCodecConfig {
    #[serde(default)]
    pub signature: u64,
    #[serde(default)]
    pub ram_encode: Vec<CodecInfo>,
    #[serde(default)]
    pub ram_decode: Vec<CodecInfo>,
    #[cfg(feature = "vram")]
    #[serde(default)]
    pub vram_encode: Vec<hwcodec::vram::FeatureContext>,
    #[cfg(feature = "vram")]
    #[serde(default)]
    pub vram_decode: Vec<hwcodec::vram::DecodeContext>,
}

// HwCodecConfig2 is used to store the config in json format,
// confy can't serde HwCodecConfig successfully if the non-first struct Vec is empty due to old toml version.
// struct T { a: Vec<A>, b: Vec<String>} will fail if b is empty, but struct T { a: Vec<String>, b: Vec<String>} is ok.
#[derive(Debug, Default, Serialize, Deserialize, Clone)]
struct HwCodecConfig2 {
    #[serde(default)]
    pub config: String,
}

// ipc server process start check process once, other process get from ipc server once
// install: --server start check process, check process send to --server,  ui get from --server
// portable: ui start check process, check process send to ui
// sciter and unilink: get from ipc server
impl HwCodecConfig {
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn set(config: String) {
        let config = serde_json::from_str(&config).unwrap_or_default();
        log::info!("set hwcodec config");
        log::debug!("{config:?}");
        #[cfg(any(windows, target_os = "macos"))]
        hbb_common::config::common_store(
            &HwCodecConfig2 {
                config: serde_json::to_string_pretty(&config).unwrap_or_default(),
            },
            "_hwcodec",
        );
        *CONFIG.lock().unwrap() = Some(config);
        *CONFIG_SET_BY_IPC.lock().unwrap() = true;
    }

    pub fn get() -> HwCodecConfig {
        #[cfg(target_os = "android")]
        {
            let info = crate::android::ffi::get_codec_info();
            log::info!("all codec info: {info:?}");
            struct T {
                name_prefix: &'static str,
                data_format: DataFormat,
            }
            let ts = vec![
                T {
                    name_prefix: "h264",
                    data_format: DataFormat::H264,
                },
                T {
                    name_prefix: "hevc",
                    data_format: DataFormat::H265,
                },
            ];
            let mut e = vec![];
            let mut d = vec![];
            if let Some(info) = info {
                ts.iter().for_each(|t| {
                    let hw_codec = info
                        .codecs
                        .iter()
                        .find(|c| {
                            !c.is_encoder
                                && c.hw == Some(true)
                                && c.low_latency == Some(true)
                                && c.mime_type == get_mime_type(t.data_format)
                        })
                        .or_else(|| {
                            info.codecs.iter().find(|c| {
                                !c.is_encoder
                                    && c.hw == Some(true)
                                    && c.mime_type == get_mime_type(t.data_format)
                            })
                        });
                    if let Some(codec) = hw_codec {
                        d.push(CodecInfo {
                            name: format!("{}_mediacodec", t.name_prefix),
                            mc_name: Some(codec.name.clone()),
                            format: t.data_format,
                            hwdevice: hwcodec::ffmpeg::AVHWDeviceType::AV_HWDEVICE_TYPE_NONE,
                            priority: 0,
                        });
                    }
                    let codecs: Vec<_> = info
                        .codecs
                        .iter()
                        .filter(|c| {
                            c.is_encoder
                                && c.mime_type.as_str() == get_mime_type(t.data_format)
                                && c.nv12
                                && c.hw == Some(true) //only use hardware codec
                        })
                        .collect();
                    let screen_wh = std::cmp::max(info.w, info.h);
                    let mut best = None;
                    if let Some(codec) = codecs
                        .iter()
                        .find(|c| c.max_width >= screen_wh && c.max_height >= screen_wh)
                    {
                        best = Some(codec.name.clone());
                    } else {
                        // find the max resolution
                        let mut max_area = 0;
                        for codec in codecs.iter() {
                            if codec.max_width * codec.max_height > max_area {
                                best = Some(codec.name.clone());
                                max_area = codec.max_width * codec.max_height;
                            }
                        }
                    }
                    if let Some(best) = best {
                        e.push(CodecInfo {
                            name: format!("{}_mediacodec", t.name_prefix),
                            mc_name: Some(best),
                            format: t.data_format,
                            hwdevice: hwcodec::ffmpeg::AVHWDeviceType::AV_HWDEVICE_TYPE_NONE,
                            priority: 0,
                        });
                    }
                });
            }
            log::debug!("e: {e:?}");
            HwCodecConfig {
                ram_encode: e,
                ram_decode: d,
                ..Default::default()
            }
        }
        #[cfg(any(windows, target_os = "macos"))]
        {
            let config = CONFIG.lock().unwrap().clone();
            match config {
                Some(c) => c,
                None => {
                    log::info!("try load cached hwcodec config");
                    let c = hbb_common::config::common_load::<HwCodecConfig2>("_hwcodec");
                    let c: HwCodecConfig = serde_json::from_str(&c.config).unwrap_or_default();
                    let new_signature = current_hwcodec_signature();
                    if c.signature == new_signature {
                        log::debug!("load cached hwcodec config: {c:?}");
                        *CONFIG.lock().unwrap() = Some(c.clone());
                        c
                    } else {
                        log::info!(
                            "gpu signature changed, {} -> {}",
                            c.signature,
                            new_signature
                        );
                        HwCodecConfig::default()
                    }
                }
            }
        }
        #[cfg(target_os = "linux")]
        {
            CONFIG.lock().unwrap().clone().unwrap_or_default()
        }
        #[cfg(target_os = "ios")]
        {
            HwCodecConfig::default()
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn get_set_value() -> Option<HwCodecConfig> {
        let set = CONFIG_SET_BY_IPC.lock().unwrap().clone();
        if set {
            CONFIG.lock().unwrap().clone()
        } else {
            None
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn already_set() -> bool {
        CONFIG_SET_BY_IPC.lock().unwrap().clone()
    }

    pub fn clear(vram: bool, encode: bool) {
        log::info!("clear hwcodec config, vram: {vram}, encode: {encode}");
        #[cfg(target_os = "android")]
        crate::android::ffi::clear_codec_info();
        #[cfg(not(target_os = "android"))]
        {
            let mut c = CONFIG.lock().unwrap();
            if let Some(c) = c.as_mut() {
                if vram {
                    #[cfg(feature = "vram")]
                    if encode {
                        c.vram_encode = vec![];
                    } else {
                        c.vram_decode = vec![];
                    }
                } else {
                    if encode {
                        c.ram_encode = vec![];
                    } else {
                        c.ram_decode = vec![];
                    }
                }
            }
        }
        crate::codec::Encoder::update(crate::codec::EncodingUpdate::Check);
    }
}

pub fn check_available_hwcodec() -> String {
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    hwcodec::common::setup_parent_death_signal();
    let ctx = EncodeContext {
        name: String::from(""),
        mc_name: None,
        width: 1280,
        height: 720,
        pixfmt: DEFAULT_PIXFMT,
        align: HW_STRIDE_ALIGN as _,
        kbs: 1000,
        fps: DEFAULT_FPS,
        gop: DEFAULT_GOP,
        quality: DEFAULT_HW_QUALITY,
        rc: RC_CBR,
        q: -1,
        thread_count: 4,
    };
    #[cfg(feature = "vram")]
    let vram = crate::vram::check_available_vram();
    #[cfg(feature = "vram")]
    let vram_string = vram.2;
    #[cfg(not(feature = "vram"))]
    let vram_string = "".to_owned();
    let c = HwCodecConfig {
        ram_encode: Encoder::available_encoders(ctx, Some(vram_string)),
        ram_decode: Decoder::available_decoders(),
        #[cfg(feature = "vram")]
        vram_encode: vram.0,
        #[cfg(feature = "vram")]
        vram_decode: vram.1,
        signature: current_hwcodec_signature(),
    };
    log::debug!("{c:?}");
    serde_json::to_string(&c).unwrap_or_default()
}

fn current_hwcodec_signature() -> u64 {
    let base = hwcodec::common::get_gpu_signature();
    #[cfg(windows)]
    {
        // Re-probe cached Windows configs once to pick up Media Foundation MFT fallback.
        base ^ 0x4d46_5f56_3100_0001
    }
    #[cfg(not(windows))]
    {
        base
    }
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub fn start_check_process() {
    if !enable_hwcodec_option() || HwCodecConfig::already_set() {
        return;
    }
    use hbb_common::allow_err;
    use std::sync::Once;
    let f = || {
        if let Ok(exe) = std::env::current_exe() {
            if let Some(_) = exe.file_name().to_owned() {
                let arg = "--check-hwcodec-config";
                if let Ok(mut child) = std::process::Command::new(exe).arg(arg).spawn() {
                    #[cfg(windows)]
                    hwcodec::common::child_exit_when_parent_exit(child.id());
                    // wait up to 30 seconds, it maybe slow on windows startup for poorly performing machines
                    for _ in 0..30 {
                        std::thread::sleep(std::time::Duration::from_secs(1));
                        if let Ok(Some(_)) = child.try_wait() {
                            break;
                        }
                    }
                    allow_err!(child.kill());
                    std::thread::sleep(std::time::Duration::from_millis(30));
                    match child.try_wait() {
                        Ok(Some(status)) => {
                            log::info!("Check hwcodec config, exit with: {status}")
                        }
                        Ok(None) => {
                            log::info!(
                                "Check hwcodec config, status not ready yet, let's really wait"
                            );
                            let res = child.wait();
                            log::info!("Check hwcodec config, wait result: {res:?}");
                        }
                        Err(e) => {
                            log::error!("Check hwcodec config, error attempting to wait: {e}")
                        }
                    }
                }
            }
        };
    };
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        std::thread::spawn(f);
    });
}

#[cfg(all(test, windows))]
mod win_mf_tests {
    use super::*;
    use hwcodec::ffmpeg_ram::encode::{EncodeContext, Encoder};
    use hwcodec::ffmpeg_ram::ffmpeg_linesize_offset_length;

    #[test]
    #[ignore]
    fn test_win_mf_hardware_encoder() {
        for name in ["h264_mf", "hevc_mf"] {
            let ctx = EncodeContext {
                name: name.to_owned(),
                mc_name: None,
                width: 1280,
                height: 720,
                pixfmt: AVPixelFormat::AV_PIX_FMT_NV12,
                align: 0,
                fps: 30,
                gop: 300,
                rc: RateControl::RC_CBR,
                quality: Quality::Quality_Default,
                kbs: 2000,
                q: -1,
                thread_count: 1,
            };
            let (_, _, len) = ffmpeg_linesize_offset_length(
                ctx.pixfmt,
                ctx.width as _,
                ctx.height as _,
                ctx.align as _,
            )
            .expect("linesize");
            let yuv = vec![128u8; len as usize];
            let mut enc = Encoder::new(ctx).expect(&format!("create {name}"));
            let (len1, key1) = {
                let frames1 = enc.encode(&yuv, 0).expect(&format!("encode frame 1 {name}"));
                assert_eq!(frames1.len(), 1, "{name} frame 1 count");
                assert_eq!(frames1[0].key, 1, "{name} frame 1 key");
                assert!(!frames1[0].data.is_empty(), "{} frame 1 bytes", name);
                (frames1[0].data.len(), frames1[0].key)
            };
            assert!(enc.set_bitrate(4000).is_ok(), "{} set_bitrate", name);
            let frames2 = enc.encode(&yuv, 33).expect(&format!("encode frame 2 {name}"));
            assert_eq!(frames2.len(), 1, "{} frame 2 count", name);
            assert!(!frames2[0].data.is_empty(), "{} frame 2 bytes", name);
            println!(
                "{name}: frame1={len1}B key={key1} frame2={}B key={}",
                frames2[0].data.len(),
                frames2[0].key
            );
        }
    }
}

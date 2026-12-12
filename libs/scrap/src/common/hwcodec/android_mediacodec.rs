use crate::{convert::*, ImageFormat, ImageRgb};
use crate::android::AndroidDecodeSurface;
use hwcodec::ffmpeg::AVPixelFormat;
use std::{
    convert::TryFrom,
    ffi::{c_char, c_int, c_void, CString},
    ptr::NonNull,
    time::{Duration, Instant},
};

type FrameCallback =
    unsafe extern "C" fn(*mut c_void, c_int, c_int, c_int, *const c_int, *const *const u8);

extern "C" {
    fn remoteplay_mediacodec_open(
        name: *const c_char,
        hevc: bool,
        width: c_int,
        height: c_int,
        data: *const u8,
        length: c_int,
        surface: *mut c_void,
        decoder: *mut *mut c_void,
    ) -> c_int;
    fn remoteplay_mediacodec_free(decoder: *mut c_void);
    fn remoteplay_mediacodec_decode(
        decoder: *mut c_void,
        data: *const u8,
        length: c_int,
        output: *mut c_void,
        callback: FrameCallback,
    ) -> c_int;
}

pub(super) struct AndroidMediaCodec {
    decoder: NonNull<c_void>,
    pub started: bool,
    stalled_since: Option<Instant>,
    unproduced_inputs: u32,
    surface: Option<AndroidDecodeSurface>,
    last_rendered_count: usize,
    width: usize,
    height: usize,
}

// The codec context belongs to the video thread and every call requires exclusive access.
unsafe impl Send for AndroidMediaCodec {}

impl AndroidMediaCodec {
    pub fn new(
        name: &str,
        hevc: bool,
        width: i32,
        height: i32,
        keyframe: &[u8],
        surface: Option<AndroidDecodeSurface>,
    ) -> Result<Option<Self>, String> {
        let name = CString::new(name).map_err(|err| err.to_string())?;
        let length = i32::try_from(keyframe.len()).map_err(|err| err.to_string())?;
        let mut decoder = std::ptr::null_mut();
        let status = unsafe {
            remoteplay_mediacodec_open(
                name.as_ptr(),
                hevc,
                width,
                height,
                keyframe.as_ptr(),
                length,
                surface.as_ref().map_or(std::ptr::null_mut(), AndroidDecodeSurface::as_ptr),
                &mut decoder,
            )
        };
        if status == 1 {
            return Ok(None); // Wait for a keyframe carrying all parameter sets.
        }
        let decoder =
            NonNull::new(decoder).ok_or_else(|| format!("MediaCodec open status {status}"))?;
        Ok(Some(Self {
            decoder,
            started: false,
            stalled_since: None,
            unproduced_inputs: 0,
            surface,
            last_rendered_count: 0,
            width: width as usize,
            height: height as usize,
        }))
    }

    pub fn decode(&mut self, data: &[u8], rgb: &mut ImageRgb) -> Result<bool, String> {
        let length = i32::try_from(data.len()).map_err(|_| "invalid packet length".to_owned())?;
        let mut output = FrameOutput {
            rgb,
            produced: false,
            invalid: false,
        };
        let result = unsafe {
            remoteplay_mediacodec_decode(
                self.decoder.as_ptr(),
                data.as_ptr(),
                length,
                (&mut output as *mut FrameOutput<'_>).cast(),
                convert_frame,
            )
        };
        if output.invalid {
            return Err("unsupported output pixels".to_owned());
        }
        if result < 0 {
            return Err(format!("MediaCodec decode status {result}"));
        }
        let produced = if self.surface.is_some() {
            if result > 0 {
                output.rgb.w = self.width;
                output.rgb.h = self.height;
                self.last_rendered_count = self
                    .last_rendered_count
                    .saturating_add(result as usize);
            }
            result > 0
        } else {
            self.last_rendered_count = self
                .last_rendered_count
                .saturating_add(usize::from(output.produced));
            output.produced
        };
        if produced {
            self.started = true;
            self.stalled_since = None;
            self.unproduced_inputs = 0;
        } else {
            self.unproduced_inputs = self.unproduced_inputs.saturating_add(1);
            let since = self.stalled_since.get_or_insert_with(Instant::now);
            let timeout = if self.started {
                Duration::from_secs(2)
            } else {
                Duration::from_secs(1)
            };
            let min_inputs = if self.started { 15 } else { 1 };
            if self.unproduced_inputs >= min_inputs && since.elapsed() > timeout {
                return Err("timed out waiting for decoder output".to_owned());
            }
        }
        Ok(produced)
    }

    pub fn surface_texture_id(&self) -> Option<i64> {
        self.surface.as_ref().filter(|_| self.started).map(|surface| surface.texture_id)
    }

    pub fn take_rendered_count(&mut self) -> usize {
        std::mem::replace(&mut self.last_rendered_count, 0)
    }
}

impl Drop for AndroidMediaCodec {
    fn drop(&mut self) {
        unsafe { remoteplay_mediacodec_free(self.decoder.as_ptr()) };
    }
}

struct FrameOutput<'a> {
    rgb: &'a mut ImageRgb,
    produced: bool,
    invalid: bool,
}

unsafe extern "C" fn convert_frame(
    output: *mut c_void,
    width: i32,
    height: i32,
    format: i32,
    strides: *const i32,
    planes: *const *const u8,
) {
    let output = &mut *output.cast::<FrameOutput<'_>>();
    // The native bridge validates dimensions and plane bounds before borrowing the buffer.
    let rgb = &mut output.rgb;
    let stride = (width as usize * 4).next_multiple_of(rgb.align());
    rgb.raw.resize(stride * height as usize, 0);
    let dst = rgb.raw.as_mut_ptr();
    let result = match (format, rgb.fmt()) {
        (f, fmt) if f == AVPixelFormat::AV_PIX_FMT_YUV420P as i32 => {
            let convert = match fmt {
                ImageFormat::ARGB => I420ToARGB,
                ImageFormat::ABGR => I420ToABGR,
                _ => {
                    output.invalid = true;
                    return;
                }
            };
            convert(
                *planes,
                *strides,
                *planes.add(1),
                *strides.add(1),
                *planes.add(2),
                *strides.add(2),
                dst,
                stride as i32,
                width,
                height,
            )
        }
        (f, fmt) if f == AVPixelFormat::AV_PIX_FMT_NV12 as i32 => {
            let convert = match fmt {
                ImageFormat::ARGB => NV12ToARGB,
                ImageFormat::ABGR => NV12ToABGR,
                _ => {
                    output.invalid = true;
                    return;
                }
            };
            convert(
                *planes,
                *strides,
                *planes.add(1),
                *strides.add(1),
                dst,
                stride as i32,
                width,
                height,
            )
        }
        _ => {
            output.invalid = true;
            return;
        }
    };
    if result == 0 {
        rgb.w = width as usize;
        rgb.h = height as usize;
        output.produced = true;
    } else {
        output.invalid = true;
    }
}

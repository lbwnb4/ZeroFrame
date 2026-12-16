#pragma once

#ifdef _WIN32

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

#include <windows.h>
#include <codecapi.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mftransform.h>
#define Quality WinDirectShowQuality
#include <strmif.h>
#undef Quality
#include <wrl/client.h>

#include "common.h"
#include "log.h"
#include "util.h"

using Microsoft::WRL::ComPtr;

inline bool is_annexb_keyframe(const uint8_t *data, size_t len, bool is_hevc) {
  size_t i = 0;
  while (i + 4 < len) {
    size_t sc = 0;
    if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1) {
      sc = 3;
    } else if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 0 &&
               data[i + 3] == 1) {
      sc = 4;
    }
    if (sc > 0 && i + sc < len) {
      uint8_t b = data[i + sc];
      if (is_hevc) {
        uint8_t nal_type = (b >> 1) & 0x3f;
        if (nal_type >= 19 && nal_type <= 21) {
          return true;
        }
      } else {
        uint8_t nal_type = b & 0x1f;
        if (nal_type == 5) {
          return true;
        }
      }
      i += sc + 1;
    } else {
      i++;
    }
  }
  return false;
}

class WinMfEncoder {
public:
  WinMfEncoder(const std::string &name, int width, int height, int pixfmt,
               int align, int fps, int gop, int kbs, RamEncodeCallback callback)
      : name_(name), is_hevc_(name.find("hevc") != std::string::npos),
        width_(width), height_(height), pixfmt_(pixfmt), align_(align),
        fps_(fps > 0 ? fps : 30), gop_(gop > 0 ? gop : 600),
        kbs_(kbs > 0 ? kbs : 2000), callback_(callback) {}

  ~WinMfEncoder() { destroy(); }

  bool init(int *linesize, int *offset, int *length) {
    if (width_ <= 0 || height_ <= 0 || (width_ & 1) != 0 || (height_ & 1) != 0) {
      LOG_ERROR("WinMfEncoder: invalid dimensions");
      return false;
    }
    if (pixfmt_ != AV_PIX_FMT_NV12 && pixfmt_ != AV_PIX_FMT_YUV420P) {
      LOG_ERROR(std::string("WinMfEncoder: unsupported pixfmt ") +
                std::to_string(pixfmt_));
      return false;
    }

    HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    if (SUCCEEDED(hr)) {
      com_inited_ = true;
    } else if (hr != RPC_E_CHANGED_MODE) {
      LOG_ERROR(std::string("WinMfEncoder: CoInitializeEx failed hr=") +
                std::to_string(hr));
      return false;
    }

    hr = MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET);
    if (FAILED(hr)) {
      LOG_ERROR(std::string("WinMfEncoder: MFStartup failed hr=") +
                std::to_string(hr));
      return false;
    }
    mf_inited_ = true;

    MFT_REGISTER_TYPE_INFO out_info = {};
    out_info.guidMajorType = MFMediaType_Video;
    out_info.guidSubtype = is_hevc_ ? MFVideoFormat_HEVC : MFVideoFormat_H264;

    IMFActivate **activates = nullptr;
    UINT32 count = 0;
    // Hardware-only: never fall back to Microsoft software MFT encoder.
    hr = MFTEnumEx(MFT_CATEGORY_VIDEO_ENCODER,
                   MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER,
                   nullptr, &out_info, &activates, &count);
    if (FAILED(hr) || count == 0 || !activates) {
      LOG_INFO(std::string("WinMfEncoder: no hardware MFT found for ") + name_);
      return false;
    }

    bool opened = false;
    for (UINT32 i = 0; i < count; ++i) {
      if (!opened && activates[i]) {
        WCHAR friendly[256] = {};
        UINT32 friendly_len = 0;
        if (SUCCEEDED(activates[i]->GetString(MFT_FRIENDLY_NAME_Attribute,
                                              friendly, 256, &friendly_len))) {
          int needed = WideCharToMultiByte(CP_UTF8, 0, friendly, -1, nullptr, 0,
                                           nullptr, nullptr);
          std::string utf8(needed > 0 ? needed - 1 : 0, '\0');
          if (needed > 1) {
            WideCharToMultiByte(CP_UTF8, 0, friendly, -1, &utf8[0], needed,
                                nullptr, nullptr);
          }
          LOG_INFO(std::string("WinMfEncoder: trying MFT ") + utf8 + " for " +
                   name_);
        }
        if (try_activate(activates[i])) {
          opened = true;
        } else {
          reset_mft();
        }
      }
      if (activates[i]) {
        activates[i]->Release();
      }
    }
    CoTaskMemFree(activates);

    if (!opened) {
      return false;
    }

    if (ffmpeg_ram_get_linesize_offset_length(pixfmt_, width_, height_, align_,
                                              linesize_, offset_, length) != 0) {
      LOG_ERROR("WinMfEncoder: failed to compute plane layout");
      return false;
    }
    for (int i = 0; i < AV_NUM_DATA_POINTERS; ++i) {
      linesize[i] = linesize_[i];
      offset[i] = offset_[i];
    }
    return true;
  }

  int set_bitrate(int kbs) {
    if (kbs <= 0 || !codec_api_) {
      return -1;
    }
    kbs_ = kbs;
    UINT32 bps = static_cast<UINT32>((std::max)(kbs, 200)) * 1000u;
    VARIANT v;
    VariantInit(&v);
    v.vt = VT_UI4;
    v.ulVal = bps;
    HRESULT hr = codec_api_->SetValue(&CODECAPI_AVEncCommonMeanBitRate, &v);
    return SUCCEEDED(hr) ? 0 : -1;
  }

  int encode(const uint8_t *data, int data_len, const void *obj, uint64_t ms) {
    if (!mft_ || !data) {
      return -1;
    }

    auto start = util::now();
    bool encoded = false;

    if (is_async_) {
      while (need_input_ <= 0) {
        if (util::elapsed_ms(start) >= ENCODE_TIMEOUT_MS) {
          LOG_ERROR("WinMfEncoder: timed out waiting for METransformNeedInput");
          return -1;
        }
        int ev_res = pump_one_event(false, obj, encoded);
        if (ev_res < 0) {
          return -1;
        }
      }
    }

    ComPtr<IMFSample> sample;
    if (!create_input_sample(data, data_len, ms, &sample)) {
      return -1;
    }

    if (first_frame_ && codec_api_) {
      VARIANT v;
      VariantInit(&v);
      v.vt = VT_UI4;
      v.ulVal = 1;
      codec_api_->SetValue(&CODECAPI_AVEncVideoForceKeyFrame, &v);
      first_frame_ = false;
    }

    HRESULT hr = mft_->ProcessInput(0, sample.Get(), 0);
    if (FAILED(hr)) {
      LOG_ERROR(std::string("WinMfEncoder: ProcessInput failed hr=") +
                std::to_string(hr));
      return -1;
    }
    if (is_async_) {
      need_input_--;
      // Wait for at least one output packet (with low-latency mode enabled,
      // hardware MFT emits 1 output per 1 input).
      while (!encoded) {
        if (util::elapsed_ms(start) >= ENCODE_TIMEOUT_MS) {
          LOG_ERROR("WinMfEncoder: timed out waiting for METransformHaveOutput");
          return -1;
        }
        int ev_res = pump_one_event(false, obj, encoded);
        if (ev_res < 0) {
          return -1;
        }
      }
      // Drain any additional queued events without blocking so need_input_
      // stays current.
      while (pump_one_event(true, obj, encoded) == 1) {
      }
    } else {
      while (true) {
        int out_res = pull_output(obj, encoded);
        if (out_res < 0) {
          return -1;
        }
        if (out_res == 0) {
          break;
        }
      }
    }

    return encoded ? 0 : -1;
  }

  void destroy() {
    reset_mft();
    if (mf_inited_) {
      MFShutdown();
      mf_inited_ = false;
    }
    if (com_inited_) {
      CoUninitialize();
      com_inited_ = false;
    }
  }

private:
  void reset_mft() {
    if (mft_) {
      if (streaming_) {
        mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
        mft_->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
        mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
        streaming_ = false;
      }
      ComPtr<IMFShutdown> shutdown;
      if (SUCCEEDED(mft_.As(&shutdown)) && shutdown) {
        shutdown->Shutdown();
      }
    }
    codec_api_.Reset();
    event_gen_.Reset();
    mft_.Reset();
    is_async_ = false;
    provides_samples_ = false;
    output_buf_size_ = 0;
    need_input_ = 0;
    first_frame_ = true;
  }

  bool try_activate(IMFActivate *activate) {
    HRESULT hr = activate->ActivateObject(IID_PPV_ARGS(&mft_));
    if (FAILED(hr) || !mft_) {
      LOG_ERROR(std::string("WinMfEncoder: ActivateObject failed hr=") +
                std::to_string(hr));
      return false;
    }

    ComPtr<IMFAttributes> attrs;
    if (SUCCEEDED(mft_->GetAttributes(&attrs)) && attrs) {
      UINT32 async_val = 0;
      if (SUCCEEDED(attrs->GetUINT32(MF_TRANSFORM_ASYNC, &async_val)) &&
          async_val != 0) {
        hr = attrs->SetUINT32(MF_TRANSFORM_ASYNC_UNLOCK, TRUE);
        if (FAILED(hr)) {
          LOG_ERROR(std::string("WinMfEncoder: async unlock failed hr=") +
                    std::to_string(hr));
          return false;
        }
        hr = mft_.As(&event_gen_);
        if (FAILED(hr) || !event_gen_) {
          LOG_ERROR("WinMfEncoder: async MFT missing IMFMediaEventGenerator");
          return false;
        }
        is_async_ = true;
      }
    }

    mft_.As(&codec_api_);
    configure_codec_api();

    if (!set_output_type()) {
      return false;
    }
    if (!set_input_type()) {
      return false;
    }

    // Re-apply low-latency / bitrate settings after media types are set, as
    // some Intel/AMD MFTs only accept CodecAPI values once types are configured.
    configure_codec_api();

    MFT_OUTPUT_STREAM_INFO stream_info = {};
    hr = mft_->GetOutputStreamInfo(0, &stream_info);
    if (FAILED(hr)) {
      LOG_ERROR(std::string("WinMfEncoder: GetOutputStreamInfo failed hr=") +
                std::to_string(hr));
      return false;
    }
    provides_samples_ =
        (stream_info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES |
                                MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES)) != 0;
    output_buf_size_ = (std::max)(
        stream_info.cbSize, static_cast<DWORD>(width_ * height_ * 2));

    hr = mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
    if (FAILED(hr)) {
      LOG_ERROR(std::string("WinMfEncoder: BEGIN_STREAMING failed hr=") +
                std::to_string(hr));
      return false;
    }
    hr = mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
    if (FAILED(hr)) {
      LOG_ERROR(std::string("WinMfEncoder: START_OF_STREAM failed hr=") +
                std::to_string(hr));
      return false;
    }
    streaming_ = true;
    return true;
  }

  void configure_codec_api() {
    if (!codec_api_) {
      return;
    }
    auto set_u32 = [&](const GUID &guid, UINT32 val) {
      VARIANT v;
      VariantInit(&v);
      v.vt = VT_UI4;
      v.ulVal = val;
      codec_api_->SetValue(&guid, &v);
    };
    auto set_bool = [&](const GUID &guid, bool val) {
      VARIANT v;
      VariantInit(&v);
      v.vt = VT_BOOL;
      v.boolVal = val ? VARIANT_TRUE : VARIANT_FALSE;
      codec_api_->SetValue(&guid, &v);
    };

    set_bool(CODECAPI_AVLowLatencyMode, true);
    VARIANT rc;
    VariantInit(&rc);
    rc.vt = VT_UI4;
    rc.ulVal = eAVEncCommonRateControlMode_CBR;
    if (FAILED(codec_api_->SetValue(&CODECAPI_AVEncCommonRateControlMode,
                                    &rc))) {
      rc.ulVal = eAVEncCommonRateControlMode_LowDelayVBR;
      codec_api_->SetValue(&CODECAPI_AVEncCommonRateControlMode, &rc);
    }
    UINT32 bps = static_cast<UINT32>((std::max)(kbs_, 200)) * 1000u;
    set_u32(CODECAPI_AVEncCommonMeanBitRate, bps);
    set_u32(CODECAPI_AVEncMPVDefaultBPictureCount, 0);
    set_u32(CODECAPI_AVEncMPVGOPSize, static_cast<UINT32>(gop_));
    set_u32(CODECAPI_AVScenarioInfo, eAVScenarioInfo_DisplayRemoting);
  }

  bool set_output_type() {
    auto build_type = [&](bool set_profile) -> ComPtr<IMFMediaType> {
      ComPtr<IMFMediaType> t;
      if (FAILED(MFCreateMediaType(&t)) || !t) {
        return nullptr;
      }
      t->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
      t->SetGUID(MF_MT_SUBTYPE,
                 is_hevc_ ? MFVideoFormat_HEVC : MFVideoFormat_H264);
      UINT32 bps = static_cast<UINT32>((std::max)(kbs_, 200)) * 1000u;
      t->SetUINT32(MF_MT_AVG_BITRATE, bps);
      t->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
      MFSetAttributeSize(t.Get(), MF_MT_FRAME_SIZE, width_, height_);
      MFSetAttributeRatio(t.Get(), MF_MT_FRAME_RATE, fps_, 1);
      MFSetAttributeRatio(t.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
      if (set_profile && !is_hevc_) {
        t->SetUINT32(MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Main);
      }
      return t;
    };

    ComPtr<IMFMediaType> out_type = build_type(true);
    if (!out_type) {
      return false;
    }
    HRESULT hr = mft_->SetOutputType(0, out_type.Get(), 0);
    if (FAILED(hr) && !is_hevc_) {
      out_type = build_type(false);
      if (out_type) {
        hr = mft_->SetOutputType(0, out_type.Get(), 0);
      }
    }
    if (FAILED(hr)) {
      LOG_ERROR(std::string("WinMfEncoder: SetOutputType failed hr=") +
                std::to_string(hr));
      return false;
    }
    return true;
  }

  bool set_input_type() {
    for (DWORD idx = 0;; ++idx) {
      ComPtr<IMFMediaType> avail;
      HRESULT hr = mft_->GetInputAvailableType(0, idx, &avail);
      if (hr == MF_E_NO_MORE_TYPES || FAILED(hr)) {
        break;
      }
      GUID subtype = {};
      if (SUCCEEDED(avail->GetGUID(MF_MT_SUBTYPE, &subtype)) &&
          subtype == MFVideoFormat_NV12) {
        avail->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
        MFSetAttributeSize(avail.Get(), MF_MT_FRAME_SIZE, width_, height_);
        MFSetAttributeRatio(avail.Get(), MF_MT_FRAME_RATE, fps_, 1);
        MFSetAttributeRatio(avail.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
        avail->SetUINT32(MF_MT_DEFAULT_STRIDE, static_cast<UINT32>(width_));
        if (SUCCEEDED(mft_->SetInputType(0, avail.Get(), 0))) {
          return true;
        }
      }
    }

    ComPtr<IMFMediaType> in_type;
    if (FAILED(MFCreateMediaType(&in_type)) || !in_type) {
      return false;
    }
    in_type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    in_type->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_NV12);
    in_type->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    MFSetAttributeSize(in_type.Get(), MF_MT_FRAME_SIZE, width_, height_);
    MFSetAttributeRatio(in_type.Get(), MF_MT_FRAME_RATE, fps_, 1);
    MFSetAttributeRatio(in_type.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
    in_type->SetUINT32(MF_MT_DEFAULT_STRIDE, static_cast<UINT32>(width_));
    HRESULT hr = mft_->SetInputType(0, in_type.Get(), 0);
    if (FAILED(hr)) {
      LOG_ERROR(std::string("WinMfEncoder: SetInputType(NV12) failed hr=") +
                std::to_string(hr));
      return false;
    }
    return true;
  }

  bool create_input_sample(const uint8_t *data, int data_len, uint64_t ms,
                           IMFSample **out_sample) {
    const int y_plane_size = width_ * height_;
    const int uv_height = height_ / 2;
    const int nv12_size = y_plane_size + width_ * uv_height;

    ComPtr<IMFMediaBuffer> buf;
    HRESULT hr = MFCreateMemoryBuffer(static_cast<DWORD>(nv12_size), &buf);
    if (FAILED(hr) || !buf) {
      return false;
    }

    BYTE *dst = nullptr;
    hr = buf->Lock(&dst, nullptr, nullptr);
    if (FAILED(hr) || !dst) {
      return false;
    }

    bool ok = true;
    if (pixfmt_ == AV_PIX_FMT_NV12) {
      const int y_stride = linesize_[0];
      const int uv_stride = linesize_[1];
      const int uv_offset = offset_[0];
      if (y_stride < width_ || uv_stride < width_ ||
          data_len < uv_offset + uv_stride * uv_height) {
        ok = false;
      } else {
        if (y_stride == width_) {
          std::memcpy(dst, data, static_cast<size_t>(y_plane_size));
        } else {
          for (int r = 0; r < height_; ++r) {
            std::memcpy(dst + r * width_, data + r * y_stride,
                        static_cast<size_t>(width_));
          }
        }
        const uint8_t *src_uv = data + uv_offset;
        BYTE *dst_uv = dst + y_plane_size;
        if (uv_stride == width_) {
          std::memcpy(dst_uv, src_uv, static_cast<size_t>(width_ * uv_height));
        } else {
          for (int r = 0; r < uv_height; ++r) {
            std::memcpy(dst_uv + r * width_, src_uv + r * uv_stride,
                        static_cast<size_t>(width_));
          }
        }
      }
    } else if (pixfmt_ == AV_PIX_FMT_YUV420P) {
      const int y_stride = linesize_[0];
      const int u_stride = linesize_[1];
      const int v_stride = linesize_[2];
      const int u_offset = offset_[0];
      const int v_offset = offset_[1];
      const int uv_width = width_ / 2;
      if (y_stride < width_ || u_stride < uv_width || v_stride < uv_width ||
          data_len < v_offset + v_stride * uv_height) {
        ok = false;
      } else {
        for (int r = 0; r < height_; ++r) {
          std::memcpy(dst + r * width_, data + r * y_stride,
                      static_cast<size_t>(width_));
        }
        const uint8_t *src_u = data + u_offset;
        const uint8_t *src_v = data + v_offset;
        BYTE *dst_uv = dst + y_plane_size;
        for (int r = 0; r < uv_height; ++r) {
          const uint8_t *ur = src_u + r * u_stride;
          const uint8_t *vr = src_v + r * v_stride;
          BYTE *dr = dst_uv + r * width_;
          for (int c = 0; c < uv_width; ++c) {
            dr[c * 2] = ur[c];
            dr[c * 2 + 1] = vr[c];
          }
        }
      }
    } else {
      ok = false;
    }

    buf->Unlock();
    if (!ok) {
      LOG_ERROR("WinMfEncoder: input buffer size mismatch");
      return false;
    }
    buf->SetCurrentLength(static_cast<DWORD>(nv12_size));

    ComPtr<IMFSample> sample;
    hr = MFCreateSample(&sample);
    if (FAILED(hr) || !sample) {
      return false;
    }
    sample->AddBuffer(buf.Get());
    sample->SetSampleTime(static_cast<LONGLONG>(ms) * 10000LL);
    sample->SetSampleDuration(10000000LL / (std::max)(fps_, 1));
    *out_sample = sample.Detach();
    return true;
  }

  // Returns 1 if an event was handled, 0 if no-wait had no event, -1 on error.
  int pump_one_event(bool no_wait, const void *obj, bool &encoded) {
    ComPtr<IMFMediaEvent> ev;
    HRESULT hr =
        event_gen_->GetEvent(no_wait ? MF_EVENT_FLAG_NO_WAIT : 0, &ev);
    if (hr == MF_E_NO_EVENTS_AVAILABLE) {
      return 0;
    }
    if (FAILED(hr) || !ev) {
      LOG_ERROR(std::string("WinMfEncoder: GetEvent failed hr=") +
                std::to_string(hr));
      return -1;
    }
    MediaEventType type = MEUnknown;
    hr = ev->GetType(&type);
    if (FAILED(hr)) {
      return -1;
    }
    if (type == METransformNeedInput) {
      need_input_++;
    } else if (type == METransformHaveOutput) {
      if (pull_output(obj, encoded) < 0) {
        return -1;
      }
    } else if (type == MEError) {
      HRESULT status = S_OK;
      ev->GetStatus(&status);
      LOG_ERROR(std::string("WinMfEncoder: MEError status=") +
                std::to_string(status));
      return -1;
    }
    return 1;
  }

  // Returns 1 if a packet was emitted, 0 if NEED_MORE_INPUT, -1 on error.
  int pull_output(const void *obj, bool &encoded) {
    for (int retry = 0; retry < 2; ++retry) {
      MFT_OUTPUT_DATA_BUFFER out_buf = {};
      out_buf.dwStreamID = 0;

      ComPtr<IMFSample> owned_sample;
      if (!provides_samples_) {
        ComPtr<IMFMediaBuffer> buf;
        if (FAILED(MFCreateSample(&owned_sample)) ||
            FAILED(MFCreateMemoryBuffer(output_buf_size_, &buf))) {
          return -1;
        }
        owned_sample->AddBuffer(buf.Get());
        out_buf.pSample = owned_sample.Get();
      }

      DWORD status = 0;
      HRESULT hr = mft_->ProcessOutput(0, 1, &out_buf, &status);
      if (out_buf.pEvents) {
        out_buf.pEvents->Release();
        out_buf.pEvents = nullptr;
      }

      if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) {
        return 0;
      }
      if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
        ComPtr<IMFMediaType> new_out;
        if (SUCCEEDED(mft_->GetOutputAvailableType(0, 0, &new_out)) &&
            new_out) {
          mft_->SetOutputType(0, new_out.Get(), 0);
          MFT_OUTPUT_STREAM_INFO si = {};
          if (SUCCEEDED(mft_->GetOutputStreamInfo(0, &si))) {
            provides_samples_ =
                (si.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES |
                               MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES)) != 0;
            output_buf_size_ = (std::max)(
                si.cbSize, static_cast<DWORD>(width_ * height_ * 2));
          }
          continue;
        }
        return -1;
      }
      if (FAILED(hr)) {
        LOG_ERROR(std::string("WinMfEncoder: ProcessOutput failed hr=") +
                  std::to_string(hr));
        return -1;
      }

      IMFSample *sample = out_buf.pSample;
      if (!sample) {
        return 0;
      }

      ComPtr<IMFMediaBuffer> contiguous;
      hr = sample->ConvertToContiguousBuffer(&contiguous);
      if (SUCCEEDED(hr) && contiguous) {
        BYTE *pkt_data = nullptr;
        DWORD pkt_len = 0;
        if (SUCCEEDED(contiguous->Lock(&pkt_data, nullptr, &pkt_len)) &&
            pkt_data && pkt_len > 0) {
          LONGLONG sample_time = 0;
          int64_t pts = 0;
          if (SUCCEEDED(sample->GetSampleTime(&sample_time))) {
            pts = sample_time / 10000LL;
          }
          UINT32 clean_point = 0;
          bool is_key =
              (SUCCEEDED(sample->GetUINT32(MFSampleExtension_CleanPoint,
                                           &clean_point)) &&
               clean_point != 0) ||
              is_annexb_keyframe(pkt_data, pkt_len, is_hevc_);
          encoded = true;
          if (callback_) {
            callback_(pkt_data, static_cast<int>(pkt_len), pts, is_key ? 1 : 0,
                      obj);
          }
          contiguous->Unlock();
        }
      }

      if (provides_samples_) {
        sample->Release();
      }
      return 1;
    }
    return -1;
  }

  std::string name_;
  bool is_hevc_ = false;
  int width_ = 0;
  int height_ = 0;
  int pixfmt_ = AV_PIX_FMT_NV12;
  int align_ = 0;
  int fps_ = 30;
  int gop_ = 600;
  int kbs_ = 2000;
  RamEncodeCallback callback_ = nullptr;

  bool com_inited_ = false;
  bool mf_inited_ = false;
  bool is_async_ = false;
  bool streaming_ = false;
  bool provides_samples_ = false;
  bool first_frame_ = true;
  DWORD output_buf_size_ = 0;
  int need_input_ = 0;

  int linesize_[AV_NUM_DATA_POINTERS] = {};
  int offset_[AV_NUM_DATA_POINTERS] = {};

  ComPtr<IMFTransform> mft_;
  ComPtr<IMFMediaEventGenerator> event_gen_;
  ComPtr<ICodecAPI> codec_api_;
};

#endif // _WIN32

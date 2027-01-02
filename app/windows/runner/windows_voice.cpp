#include "windows_voice.h"

#include <shellapi.h>

#include <algorithm>
#include <cmath>
#include <cstring>

#include "utils.h"

namespace {

void WriteLe16(std::vector<uint8_t>* out, uint16_t value) {
  out->push_back(static_cast<uint8_t>(value & 0xFFu));
  out->push_back(static_cast<uint8_t>((value >> 8) & 0xFFu));
}

void WriteLe32(std::vector<uint8_t>* out, uint32_t value) {
  out->push_back(static_cast<uint8_t>(value & 0xFFu));
  out->push_back(static_cast<uint8_t>((value >> 8) & 0xFFu));
  out->push_back(static_cast<uint8_t>((value >> 16) & 0xFFu));
  out->push_back(static_cast<uint8_t>((value >> 24) & 0xFFu));
}

double ComputeNormalizedLevel(const uint8_t* data, size_t bytes) {
  int peak = 0;
  for (size_t i = 0; i + 1 < bytes; i += 2) {
    int16_t sample = 0;
    std::memcpy(&sample, data + i, sizeof(sample));
    int magnitude = sample < 0 ? -static_cast<int>(sample) : static_cast<int>(sample);
    if (magnitude > peak) {
      peak = magnitude;
    }
  }
  if (peak <= 45) {
    return 0.0;
  }
  double level = std::sqrt(static_cast<double>(peak - 45) / 4800.0);
  return std::min(1.0, std::max(0.0, level));
}

}  // namespace

WindowsVoiceCapture::~WindowsVoiceCapture() { Cancel(); }

bool WindowsVoiceCapture::IsAvailable() { return ::waveInGetNumDevs() > 0; }

std::vector<WindowsVoiceDevice> WindowsVoiceCapture::ListDevices() {
  std::vector<WindowsVoiceDevice> devices;
  UINT count = ::waveInGetNumDevs();
  devices.reserve(count);
  for (UINT i = 0; i < count; ++i) {
    WAVEINCAPSW caps{};
    if (::waveInGetDevCapsW(i, &caps, sizeof(caps)) == MMSYSERR_NOERROR) {
      WindowsVoiceDevice dev;
      dev.id = static_cast<int>(i);
      dev.name = Utf8FromUtf16(caps.szPname);
      devices.push_back(std::move(dev));
    }
  }
  return devices;
}

bool WindowsVoiceCapture::OpenPrivacySettings() {
  HINSTANCE res = ::ShellExecuteW(nullptr, L"open",
                                  L"ms-settings:privacy-microphone", nullptr,
                                  nullptr, SW_SHOWNORMAL);
  return reinterpret_cast<intptr_t>(res) > 32;
}

bool WindowsVoiceCapture::Start(HWND hwnd, UINT message_id, int session_id,
                                int max_seconds, int device_id,
                                std::string* error_out) {
  Teardown(false);

  if (!IsAvailable()) {
    if (error_out) *error_out = "no_input_device";
    return false;
  }

  int clamped_seconds = std::min(std::max(max_seconds, 1), 600);
  UINT dev_count = ::waveInGetNumDevs();
  UINT target_device = WAVE_MAPPER;
  if (device_id >= 0 && static_cast<UINT>(device_id) < dev_count) {
    target_device = static_cast<UINT>(device_id);
  }

  event_ = ::CreateEventW(nullptr, FALSE, FALSE, nullptr);
  if (event_ == nullptr) {
    if (error_out) *error_out = "create_event_failed";
    return false;
  }

  WAVEFORMATEX format{};
  format.wFormatTag = WAVE_FORMAT_PCM;
  format.nChannels = kChannels;
  format.nSamplesPerSec = kSampleRate;
  format.wBitsPerSample = kBitsPerSample;
  format.nBlockAlign = static_cast<WORD>((kChannels * kBitsPerSample) / 8);
  format.nAvgBytesPerSec = format.nSamplesPerSec * format.nBlockAlign;
  format.cbSize = 0;

  MMRESULT rc = ::waveInOpen(&wave_in_, target_device, &format,
                             reinterpret_cast<DWORD_PTR>(event_), 0,
                             CALLBACK_EVENT);
  if (rc != MMSYSERR_NOERROR && target_device != WAVE_MAPPER) {
    // Fall back to Windows default capture device if selected device vanished.
    rc = ::waveInOpen(&wave_in_, WAVE_MAPPER, &format,
                      reinterpret_cast<DWORD_PTR>(event_), 0, CALLBACK_EVENT);
  }
  if (rc != MMSYSERR_NOERROR || wave_in_ == nullptr) {
    Teardown(false);
    if (error_out) {
      *error_out = "waveInOpen_failed_" + std::to_string(static_cast<int>(rc));
    }
    return false;
  }

  {
    std::lock_guard<std::mutex> lock(mutex_);
    hwnd_ = hwnd;
    message_id_ = message_id;
    session_id_ = session_id;
    max_bytes_ = static_cast<size_t>(clamped_seconds) * kSampleRate * 2u;
    pcm_buffer_.clear();
    pcm_buffer_.reserve(std::min<size_t>(max_bytes_, 640000u));
  }

  for (int i = 0; i < kBufferCount; ++i) {
    buffers_[i].assign(kChunkBytes, 0);
    std::memset(&headers_[i], 0, sizeof(WAVEHDR));
    headers_[i].lpData = reinterpret_cast<LPSTR>(buffers_[i].data());
    headers_[i].dwBufferLength = static_cast<DWORD>(buffers_[i].size());
    header_prepared_[i] = false;

    if (::waveInPrepareHeader(wave_in_, &headers_[i], sizeof(WAVEHDR)) !=
        MMSYSERR_NOERROR) {
      Teardown(false);
      if (error_out) *error_out = "waveInPrepareHeader_failed";
      return false;
    }
    header_prepared_[i] = true;

    if (::waveInAddBuffer(wave_in_, &headers_[i], sizeof(WAVEHDR)) !=
        MMSYSERR_NOERROR) {
      Teardown(false);
      if (error_out) *error_out = "waveInAddBuffer_failed";
      return false;
    }
  }

  if (::waveInStart(wave_in_) != MMSYSERR_NOERROR) {
    Teardown(false);
    if (error_out) *error_out = "waveInStart_failed";
    return false;
  }

  running_.store(true, std::memory_order_release);
  worker_ = std::thread(&WindowsVoiceCapture::WorkerLoop, this);
  return true;
}

void WindowsVoiceCapture::WorkerLoop() {
  while (running_.load(std::memory_order_acquire)) {
    ::WaitForSingleObject(event_, 60);

    bool hit_limit = false;
    for (int i = 0; i < kBufferCount; ++i) {
      if ((headers_[i].dwFlags & WHDR_DONE) == 0) {
        continue;
      }

      DWORD recorded = headers_[i].dwBytesRecorded;
      if (recorded > 0 && running_.load(std::memory_order_acquire)) {
        size_t copy_len = static_cast<size_t>(recorded);
        int sid = 0;
        {
          std::lock_guard<std::mutex> lock(mutex_);
          sid = session_id_;
          if (pcm_buffer_.size() < max_bytes_) {
            size_t room = max_bytes_ - pcm_buffer_.size();
            if (copy_len > room) {
              copy_len = room;
              hit_limit = true;
            }
            const uint8_t* ptr = buffers_[i].data();
            pcm_buffer_.insert(pcm_buffer_.end(), ptr, ptr + copy_len);
            if (pcm_buffer_.size() >= max_bytes_) {
              hit_limit = true;
            }
          } else {
            copy_len = 0;
            hit_limit = true;
          }
        }

        if (copy_len > 0) {
          auto* ev = new WindowsVoiceEvent();
          ev->kind = WindowsVoiceEventKind::kChunk;
          ev->session_id = sid;
          ev->level = ComputeNormalizedLevel(buffers_[i].data(), copy_len);
          ev->pcm.assign(buffers_[i].data(), buffers_[i].data() + copy_len);
          PostEvent(ev);
        }
      }

      if (hit_limit) {
        running_.store(false, std::memory_order_release);
        auto* ev = new WindowsVoiceEvent();
        ev->kind = WindowsVoiceEventKind::kLimit;
        {
          std::lock_guard<std::mutex> lock(mutex_);
          ev->session_id = session_id_;
        }
        PostEvent(ev);
        break;
      }

      if (running_.load(std::memory_order_acquire) && wave_in_ != nullptr) {
        headers_[i].dwBytesRecorded = 0;
        headers_[i].dwFlags &= ~static_cast<DWORD>(WHDR_DONE);
        if (::waveInAddBuffer(wave_in_, &headers_[i], sizeof(WAVEHDR)) !=
            MMSYSERR_NOERROR) {
          running_.store(false, std::memory_order_release);
          auto* ev = new WindowsVoiceEvent();
          ev->kind = WindowsVoiceEventKind::kError;
          ev->error_code = 100;
          {
            std::lock_guard<std::mutex> lock(mutex_);
            ev->session_id = session_id_;
          }
          PostEvent(ev);
          break;
        }
      }
    }
  }
}

void WindowsVoiceCapture::PostEvent(WindowsVoiceEvent* event) {
  HWND target = nullptr;
  UINT msg = 0;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    target = hwnd_;
    msg = message_id_;
  }
  if (target == nullptr || msg == 0 ||
      !::PostMessageW(target, msg, 0, reinterpret_cast<LPARAM>(event))) {
    delete event;
  }
}

bool WindowsVoiceCapture::Stop(std::vector<uint8_t>* wav_out) {
  Teardown(true);
  std::vector<uint8_t> pcm;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    pcm.swap(pcm_buffer_);
  }
  if (wav_out != nullptr) {
    *wav_out = pcm.empty() ? std::vector<uint8_t>() : BuildWav(pcm);
  }
  return !pcm.empty();
}

void WindowsVoiceCapture::Cancel() { Teardown(false); }

void WindowsVoiceCapture::Teardown(bool keep_pcm) {
  running_.store(false, std::memory_order_release);
  if (event_ != nullptr) {
    ::SetEvent(event_);
  }
  if (wave_in_ != nullptr) {
    ::waveInReset(wave_in_);
  }
  if (worker_.joinable()) {
    worker_.join();
  }
  if (wave_in_ != nullptr) {
    // Capture any final flushed bytes when stopping normally.
    if (keep_pcm) {
      std::lock_guard<std::mutex> lock(mutex_);
      for (int i = 0; i < kBufferCount; ++i) {
        if ((headers_[i].dwFlags & WHDR_DONE) != 0 &&
            headers_[i].dwBytesRecorded > 0 &&
            pcm_buffer_.size() < max_bytes_) {
          size_t room = max_bytes_ - pcm_buffer_.size();
          size_t take = std::min<size_t>(
              static_cast<size_t>(headers_[i].dwBytesRecorded), room);
          pcm_buffer_.insert(pcm_buffer_.end(), buffers_[i].data(),
                             buffers_[i].data() + take);
          headers_[i].dwBytesRecorded = 0;
        }
      }
    }
    for (int i = 0; i < kBufferCount; ++i) {
      if (header_prepared_[i]) {
        ::waveInUnprepareHeader(wave_in_, &headers_[i], sizeof(WAVEHDR));
        header_prepared_[i] = false;
      }
      buffers_[i].clear();
    }
    ::waveInClose(wave_in_);
    wave_in_ = nullptr;
  }
  if (event_ != nullptr) {
    ::CloseHandle(event_);
    event_ = nullptr;
  }
  if (!keep_pcm) {
    std::lock_guard<std::mutex> lock(mutex_);
    pcm_buffer_.clear();
  }
}

std::vector<uint8_t> WindowsVoiceCapture::BuildWav(
    const std::vector<uint8_t>& pcm) {
  const uint32_t data_bytes = static_cast<uint32_t>(pcm.size());
  const uint32_t riff_size = 36u + data_bytes;
  const uint16_t block_align =
      static_cast<uint16_t>((kChannels * kBitsPerSample) / 8);
  const uint32_t byte_rate = static_cast<uint32_t>(kSampleRate) * block_align;

  std::vector<uint8_t> wav;
  wav.reserve(44u + pcm.size());
  wav.insert(wav.end(), {'R', 'I', 'F', 'F'});
  WriteLe32(&wav, riff_size);
  wav.insert(wav.end(), {'W', 'A', 'V', 'E', 'f', 'm', 't', ' '});
  WriteLe32(&wav, 16u);
  WriteLe16(&wav, 1u);  // PCM
  WriteLe16(&wav, static_cast<uint16_t>(kChannels));
  WriteLe32(&wav, static_cast<uint32_t>(kSampleRate));
  WriteLe32(&wav, byte_rate);
  WriteLe16(&wav, block_align);
  WriteLe16(&wav, static_cast<uint16_t>(kBitsPerSample));
  wav.insert(wav.end(), {'d', 'a', 't', 'a'});
  WriteLe32(&wav, data_bytes);
  wav.insert(wav.end(), pcm.begin(), pcm.end());
  return wav;
}

#ifndef RUNNER_WINDOWS_VOICE_H_
#define RUNNER_WINDOWS_VOICE_H_

#include <windows.h>
#include <mmsystem.h>

#include <atomic>
#include <cstdint>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

struct WindowsVoiceDevice {
  int id = -1;
  std::string name;
};

enum class WindowsVoiceEventKind {
  kChunk,
  kLimit,
  kError,
};

struct WindowsVoiceEvent {
  WindowsVoiceEventKind kind = WindowsVoiceEventKind::kChunk;
  int session_id = 0;
  double level = 0.0;
  int error_code = 0;
  std::vector<uint8_t> pcm;
};

// Native 16 kHz mono PCM16 microphone capture backed by WinMM CALLBACK_EVENT.
// Safe to call Start/Stop/Cancel from the Win32 UI thread; events are posted
// back to |hwnd| via PostMessageW so Flutter channel calls remain on UI thread.
class WindowsVoiceCapture {
 public:
  WindowsVoiceCapture() = default;
  ~WindowsVoiceCapture();

  WindowsVoiceCapture(const WindowsVoiceCapture&) = delete;
  WindowsVoiceCapture& operator=(const WindowsVoiceCapture&) = delete;

  static bool IsAvailable();
  static std::vector<WindowsVoiceDevice> ListDevices();
  static bool OpenPrivacySettings();

  bool Start(HWND hwnd, UINT message_id, int session_id, int max_seconds,
             int device_id, std::string* error_out);
  bool Stop(std::vector<uint8_t>* wav_out);
  void Cancel();

 private:
  static constexpr int kSampleRate = 16000;
  static constexpr int kChannels = 1;
  static constexpr int kBitsPerSample = 16;
  static constexpr int kBufferCount = 4;
  static constexpr int kChunkBytes = 1280;  // 40 ms @ 16 kHz mono PCM16

  void WorkerLoop();
  void Teardown(bool keep_pcm);
  void PostEvent(WindowsVoiceEvent* event);
  static std::vector<uint8_t> BuildWav(const std::vector<uint8_t>& pcm);

  std::mutex mutex_;
  std::atomic<bool> running_{false};
  HWND hwnd_ = nullptr;
  UINT message_id_ = 0;
  int session_id_ = 0;
  size_t max_bytes_ = 0;

  HWAVEIN wave_in_ = nullptr;
  HANDLE event_ = nullptr;
  WAVEHDR headers_[kBufferCount]{};
  std::vector<uint8_t> buffers_[kBufferCount];
  bool header_prepared_[kBufferCount]{};
  std::thread worker_;
  std::vector<uint8_t> pcm_buffer_;
};

#endif  // RUNNER_WINDOWS_VOICE_H_

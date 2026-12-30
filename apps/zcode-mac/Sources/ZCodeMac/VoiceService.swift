import AppKit
import AVFoundation
import Foundation
import Observation
import Speech
import ZCodeCore

@MainActor
@Observable
public final class NativeSpeechOutputService: NSObject, AVSpeechSynthesizerDelegate {
  private let synthesizer = AVSpeechSynthesizer()
  public var speakingMessageID: String?

  public override init() {
    super.init()
    synthesizer.delegate = self
  }

  public func toggleSpeak(messageID: String, markdownText: String) {
    if speakingMessageID == messageID {
      stop()
      return
    }
    stop()
    let spoken = SpeechTextSanitizer.plainTextForSpeech(from: markdownText)
    guard !spoken.isEmpty else { return }

    speakingMessageID = messageID
    let utterance = AVSpeechUtterance(string: spoken)
    utterance.rate = AVSpeechUtteranceDefaultSpeechRate
    synthesizer.speak(utterance)
  }

  public func stop() {
    if synthesizer.isSpeaking {
      synthesizer.stopSpeaking(at: .immediate)
    }
    speakingMessageID = nil
  }

  nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    Task { @MainActor [weak self] in
      if self?.synthesizer.isSpeaking == false {
        self?.speakingMessageID = nil
      }
    }
  }

  nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    Task { @MainActor [weak self] in
      if self?.synthesizer.isSpeaking == false {
        self?.speakingMessageID = nil
      }
    }
  }
}

@MainActor
@Observable
public final class NativeVoiceInputService {
  public var isRecording = false
  public var errorMessage: String?

  private var audioEngine: AVAudioEngine?
  private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
  private var recognitionTask: SFSpeechRecognitionTask?
  private var prefixText: String = ""

  public init() {}

  public func toggleRecording(draft: ComposerDraftState, onWillStart: @escaping () -> Void) {
    if isRecording {
      stop()
      return
    }
    errorMessage = nil
    onWillStart()

    Task {
      let granted = await requestPermissions()
      guard granted else {
        errorMessage = "Microphone or Speech Recognition access is disabled in System Settings."
        return
      }
      startEngine(draft: draft)
    }
  }

  public func stop() {
    audioEngine?.stop()
    audioEngine?.inputNode.removeTap(onBus: 0)
    recognitionRequest?.endAudio()
    recognitionTask?.cancel()
    audioEngine = nil
    recognitionRequest = nil
    recognitionTask = nil
    isRecording = false
  }

  public func openPrivacySettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
      NSWorkspace.shared.open(url)
    }
  }

  private func requestPermissions() async -> Bool {
    let micGranted = await withCheckedContinuation { continuation in
      AVCaptureDevice.requestAccess(for: .audio) { allowed in
        continuation.resume(returning: allowed)
      }
    }
    guard micGranted else { return false }

    let speechStatus = await withCheckedContinuation { continuation in
      SFSpeechRecognizer.requestAuthorization { status in
        continuation.resume(returning: status)
      }
    }
    return speechStatus == .authorized
  }

  private func startEngine(draft: ComposerDraftState) {
    stop()
    guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
      errorMessage = "Speech recognition is currently unavailable for your locale."
      return
    }

    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    if recognizer.supportsOnDeviceRecognition {
      request.requiresOnDeviceRecognition = true
    }

    let engine = AVAudioEngine()
    let inputNode = engine.inputNode
    let format = inputNode.outputFormat(forBus: 0)
    guard format.channelCount > 0, format.sampleRate > 0 else {
      errorMessage = "No active microphone input device found."
      return
    }

    prefixText = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)

    inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
      request.append(buffer)
    }

    do {
      engine.prepare()
      try engine.start()
    } catch {
      inputNode.removeTap(onBus: 0)
      errorMessage = "Could not start microphone: \(error.localizedDescription)"
      return
    }

    audioEngine = engine
    recognitionRequest = request
    isRecording = true

    recognitionTask = recognizer.recognitionTask(with: request) { [weak self, weak draft] result, error in
      Task { @MainActor in
        guard let self else { return }
        if let result, let draft {
          let spoken = result.bestTranscription.formattedString
          if self.prefixText.isEmpty {
            draft.text = spoken
          } else if spoken.isEmpty {
            draft.text = self.prefixText
          } else {
            draft.text = "\(self.prefixText) \(spoken)"
          }
          if result.isFinal {
            self.stop()
          }
        }
        if let error, self.isRecording {
          let nsErr = error as NSError
          // Ignore normal cancellation code when user stops recording
          if !(nsErr.domain == "kAFAssistantErrorDomain" && nsErr.code == 216) {
            self.errorMessage = error.localizedDescription
          }
          self.stop()
        }
      }
    }
  }
}

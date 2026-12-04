//
//  NotchView.swift
//  OSKO
//

import Foundation
import SwiftUI

/// Isolated floating body view so its subtle motion `@State` never triggers re-evaluation of the chat `ScrollView` or `TextField`.
private struct OSKOFloatingBodyView: View {
    @ObservedObject var viewModel: OSKOViewModel
    @State private var floatStartTime = Date().timeIntervalSinceReferenceDate
    @State private var floatOffset: CGSize = .zero
    @State private var floatTiltDegrees: Double = 0.0

    var body: some View {
        ZStack {
            Image("OSKOGlassBody")
                .resizable()
                .aspectRatio(contentMode: .fit)

            OSKOEyesView(viewModel: viewModel)

            if !viewModel.isModelLoaded && viewModel.modelError == nil {
                Circle()
                    .fill(Color.oskoSilver.opacity(0.75))
                    .frame(width: 3.5, height: 3.5)
                    .offset(x: 15, y: 12)
                    .accessibilityLabel("Cargando modelo")
            }
        }
        .frame(
            width: OSKOPanelLayout.collapsedBodySize.width,
            height: OSKOPanelLayout.collapsedBodySize.height
        )
        .contentShape(Ellipse())
        .rotationEffect(.degrees(floatTiltDegrees))
        .offset(floatOffset)
        .onTapGesture {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.85)) {
                viewModel.togglePanelExpanded()
            }
        }
        .task {
            while !Task.isCancelled {
                if !viewModel.isThinking {
                    let elapsed = Date().timeIntervalSinceReferenceDate - floatStartTime
                    let pose = OSKOGazeMath.floatingPose(
                        at: elapsed,
                        emotion: viewModel.currentEmotion,
                        isThinking: false
                    )
                    floatOffset = pose.offset
                    floatTiltDegrees = pose.tiltDegrees
                }
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
    }
}

struct NotchView: View {
    @ObservedObject var viewModel: OSKOViewModel
    @State private var scrollTask: Task<Void, Never>?

    private var canSend: Bool {
        viewModel.isModelLoaded
            && !viewModel.isThinking
            && !viewModel.userInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Coalesces scroll requests: streaming tokens and message appends can fire several `onChange`
    /// actions inside one frame, so only the last request per ~frame performs the scroll.
    private func scheduleScrollToBottom(_ proxy: ScrollViewProxy) {
        scrollTask?.cancel()
        scrollTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled, let lastID = viewModel.chatHistory.last?.id else { return }
            proxy.scrollTo(lastID, anchor: .bottom)
        }
    }

    private var activeLanguageBadge: String {
        viewModel.activeSpeechLocale.lowercased().hasPrefix("es") ? "ES" : "EN"
    }

    var body: some View {
        // When expanded, spacing is negative so the card keeps its pre-48pt-body position
        // (OSKOPanelLayout.expandedCardTopInset); the body is raised above the card via zIndex.
        VStack(spacing: viewModel.isPanelExpanded ? OSKOPanelLayout.expandedBodyToCardSpacing : 8) {
            OSKOFloatingBodyView(viewModel: viewModel)
                .zIndex(1)

            if viewModel.isPanelExpanded {
                VStack(spacing: 0) {
                    statusHeader

                    if !viewModel.chatHistory.isEmpty {
                        ScrollViewReader { proxy in
                            ScrollView {
                                VStack(alignment: .leading, spacing: 12) {
                                    ForEach(viewModel.chatHistory) { message in
                                        ChatBubble(
                                            message: message,
                                            onSpeak: (!message.isUser && !message.isError)
                                                ? { viewModel.speakMessage(message.text) }
                                                : nil
                                        )
                                        .id(message.id)
                                    }
                                }
                                .padding()
                            }
                            .frame(maxHeight: 340)
                            .onChange(of: viewModel.chatHistory.count) { _, _ in
                                scheduleScrollToBottom(proxy)
                            }
                            .onChange(of: viewModel.chatHistory.last?.text) { _, _ in
                                scheduleScrollToBottom(proxy)
                            }
                        }
                    }

                    HStack(spacing: 6) {
                        Button(action: { viewModel.toggleVoiceListening() }) {
                            Image(systemName: viewModel.isListening ? "mic.fill" : "mic")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 14, height: 14)
                                .padding(7)
                                .background(
                                    Circle()
                                        .fill(viewModel.isListening ? Color.oskoTurquoise : Color.white.opacity(0.08))
                                )
                                .foregroundStyle(viewModel.isListening ? Color.oskoAmber : Color.oskoSilver)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(viewModel.isListening ? "Detener escucha de voz" : "Activar escucha de voz")

                        Button(action: { viewModel.toggleSpeechLocaleBetweenSpanishAndEnglish() }) {
                            Text(activeLanguageBadge)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(Color.white.opacity(0.08))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(Color.oskoSilver.opacity(0.22), lineWidth: 0.75)
                                )
                                .foregroundStyle(Color.oskoSilver)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Cambiar idioma de reconocimiento de voz (\(activeLanguageBadge))")

                        TextField("Piensa conmigo...", text: $viewModel.userInput)
                            .textFieldStyle(.plain)
                            .padding(10)
                            .background(Color.white.opacity(0.08))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(Color.white.opacity(0.14), lineWidth: 1)
                            )
                            .clipShape(.rect(cornerRadius: 8))
                            .foregroundStyle(.white)
                            .onSubmit {
                                submitMessage()
                            }

                        Button(action: { viewModel.handleSpeakerButtonTapped() }) {
                            Image(systemName: viewModel.isVoiceOutputEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 15, height: 15)
                                .padding(6)
                                .foregroundStyle(viewModel.isVoiceOutputEnabled ? Color.oskoAmber : Color.oskoSilver.opacity(0.45))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(viewModel.isVoiceOutputEnabled ? "Escuchar o silenciar voz de OSKO" : "Activar voz de OSKO")

                        Button(action: submitMessage) {
                            Image(systemName: "arrow.up.circle.fill")
                                .resizable()
                                .frame(width: 28, height: 28)
                                .foregroundStyle(canSend ? Color.oskoAmber : Color.oskoSilver.opacity(0.35))
                        }
                        .buttonStyle(.plain)
                        .disabled(!canSend)
                        .accessibilityLabel("Enviar mensaje")
                    }
                    .padding()
                }
                .frame(width: OSKOPanelLayout.expandedCardWidth)
                .background(
                    ZStack {
                        Rectangle().fill(.ultraThinMaterial).opacity(0.55)
                        Color.oskoPetrolBlue.opacity(0.20)
                        LinearGradient(
                            colors: [Color.white.opacity(0.10), Color.oskoTurquoise.opacity(0.06)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                    .clipShape(.rect(cornerRadius: 20))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 20)
                        .stroke(
                            LinearGradient(
                                colors: [Color.white.opacity(0.35), Color.oskoTurquoise.opacity(0.12)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1
                        )
                )
                .environment(\.colorScheme, .dark)
                .shadow(color: .black.opacity(0.25), radius: 16, x: 0, y: 6)
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            Spacer(minLength: 0)
        }
        .padding(.top, OSKOPanelLayout.topPadding)
        .frame(
            width: viewModel.isPanelExpanded
                ? OSKOPanelLayout.expandedPanelSize.width
                : OSKOPanelLayout.collapsedPanelSize.width,
            height: viewModel.isPanelExpanded
                ? OSKOPanelLayout.expandedPanelSize.height
                : OSKOPanelLayout.collapsedPanelSize.height,
            alignment: .top
        )
    }

    @ViewBuilder
    private var statusHeader: some View {
        if let error = viewModel.modelError {
            HStack(spacing: 8) {
                Text("Error al cargar: \(error)")
                    .font(.caption2)
                    .foregroundStyle(Color.oskoSilver)
                    .lineLimit(2)
                Spacer()
                Button("Reintentar") {
                    viewModel.retryModelLoad()
                }
                .font(.caption2.weight(.medium))
                .foregroundStyle(Color.oskoAmber)
                .buttonStyle(.plain)
            }
            .padding(.horizontal)
            .padding(.top, 12)
        } else if !viewModel.isModelLoaded {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.oskoSilver.opacity(0.85))
                    .frame(width: 5, height: 5)
                Text("Despertando...")
                    .font(.caption2)
                    .foregroundStyle(Color.oskoSilver)
                Spacer()
            }
            .padding(.horizontal)
            .padding(.top, 12)
        } else if let status = viewModel.inputStatus {
            HStack(spacing: 6) {
                Text(status)
                    .font(.caption2)
                    .foregroundStyle(Color.oskoAmber)
                Spacer()
            }
            .padding(.horizontal)
            .padding(.top, 12)
        } else if viewModel.isThinking {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.oskoAmber.opacity(0.85))
                    .frame(width: 5, height: 5)
                Text("Pensando...")
                    .font(.caption2)
                    .foregroundStyle(Color.oskoSilver)
                Spacer()
            }
            .padding(.horizontal)
            .padding(.top, 12)
        } else if viewModel.isListening {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.oskoTurquoise)
                    .frame(width: 5, height: 5)
                Text("Escuchando (\(viewModel.activeSpeechLocale))...")
                    .font(.caption2)
                    .foregroundStyle(Color.oskoSilver)
                Spacer()
            }
            .padding(.horizontal)
            .padding(.top, 12)
        } else if let speechMessage = viewModel.speechStatusMessage {
            HStack(spacing: 6) {
                Text(speechMessage)
                    .font(.caption2)
                    .foregroundStyle(Color.oskoSilver)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal)
            .padding(.top, 12)
        }
    }

    private func submitMessage() {
        // Always go through sendMessage when there is text: a rejected send keeps the text and shows a status line.
        guard !viewModel.userInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        withAnimation(.spring(response: 0.30, dampingFraction: 0.85)) {
            viewModel.setPanelExpanded(true)
        }
        viewModel.sendMessage()
    }
}

struct ChatBubble: View {
    let message: ChatMessage
    var onSpeak: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            if message.isUser { Spacer() }

            Text(message.text)
                .padding(10)
                .background(message.isUser ? Color.oskoTurquoise.opacity(0.75) : Color.white.opacity(0.10))
                .foregroundStyle(message.isUser ? .white : Color.oskoSilver)
                .clipShape(.rect(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.white.opacity(message.isUser ? 0.15 : 0.12), lineWidth: 1)
                )

            if let onSpeak {
                Button(action: onSpeak) {
                    Image(systemName: "speaker.wave.2.fill")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 11, height: 11)
                        .padding(5)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                        .foregroundStyle(Color.oskoAmber)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Escuchar respuesta de OSKO")
            }

            if !message.isUser { Spacer() }
        }
    }
}

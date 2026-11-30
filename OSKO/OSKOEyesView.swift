//
//  OSKOEyesView.swift
//  OSKO
//
//  Created by Oscar Info Giraldo on 6/11/26.
//

import AppKit
import Foundation
import SwiftUI

struct OSKOEyesView: View {
    @ObservedObject var viewModel: OSKOViewModel
    @State private var isBlinking = false
    @State private var displayGazeOffset: CGSize = .zero

    /// Single multiplier applied to every eye dimension (sizes, spacing, offsets, gaze).
    private static let eyeScale: CGFloat = 1.7
    /// Eyes sit slightly below the geometric center to match the blob's dark inner core.
    private static let verticalBias: CGFloat = 2.0

    private var k: CGFloat { Self.eyeScale }

    private struct EyeStyle: Equatable {
        let leftSize: CGSize
        let rightSize: CGSize
        let leftCornerRadius: CGFloat
        let rightCornerRadius: CGFloat
        let leftRotation: Angle
        let rightRotation: Angle
        let leftOffsetY: CGFloat
        let rightOffsetY: CGFloat
        let spacing: CGFloat
        let opacity: Double
        let groupRotation: Angle
    }

    var body: some View {
        let style = eyeStyle(for: viewModel.currentEmotion)
        let blinkFactor: CGFloat = isBlinking ? 0.15 : 1.0

        HStack(spacing: style.spacing * k) {
            eye(
                size: style.leftSize,
                cornerRadius: style.leftCornerRadius,
                rotation: style.leftRotation,
                offsetY: style.leftOffsetY,
                opacity: style.opacity,
                blinkFactor: blinkFactor
            )
            eye(
                size: style.rightSize,
                cornerRadius: style.rightCornerRadius,
                rotation: style.rightRotation,
                offsetY: style.rightOffsetY,
                opacity: style.opacity,
                blinkFactor: blinkFactor
            )
        }
        .rotationEffect(style.groupRotation)
        .offset(
            x: displayGazeOffset.width * k,
            y: displayGazeOffset.height * k + Self.verticalBias
        )
        .frame(width: 26 * k, height: 14 * k)
        .scaleEffect(viewModel.isThinking ? 0.85 : 1.0)
        .animation(.easeInOut(duration: 0.25), value: viewModel.currentEmotion)
        .animation(.easeInOut(duration: 0.22), value: viewModel.isThinking)
        .task {
            while !Task.isCancelled {
                let interval = Double.random(in: 2.8...4.5)
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { break }

                withAnimation(.easeInOut(duration: 0.08)) {
                    isBlinking = true
                }
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled else { break }

                withAnimation(.easeInOut(duration: 0.1)) {
                    isBlinking = false
                }
            }
        }
        .task {
            while !Task.isCancelled {
                if !viewModel.isThinking {
                    let next = viewModel.updateGaze(forCursorScreenPoint: NSEvent.mouseLocation)
                    if abs(next.width - displayGazeOffset.width) > 0.02
                        || abs(next.height - displayGazeOffset.height) > 0.02 {
                        displayGazeOffset = next
                    }
                }
                try? await Task.sleep(for: .milliseconds(90))
            }
        }
    }

    private func eye(
        size: CGSize,
        cornerRadius: CGFloat,
        rotation: Angle,
        offsetY: CGFloat,
        opacity: Double,
        blinkFactor: CGFloat
    ) -> some View {
        let height = max(1.0, size.height * k * blinkFactor)
        let highlight = min(size.width, size.height) * k * 0.32
        return RoundedRectangle(cornerRadius: cornerRadius * k, style: .continuous)
            .fill(Color.oskoAmber.opacity(opacity))
            .frame(width: size.width * k, height: height)
            .overlay(alignment: .topLeading) {
                Circle()
                    .fill(Color.white.opacity(0.85))
                    .frame(width: highlight, height: highlight)
                    .padding(.leading, size.width * k * 0.16)
                    .padding(.top, size.height * k * 0.14)
                    .scaleEffect(blinkFactor < 1 ? 0.01 : 1)
                    .opacity(blinkFactor < 1 ? 0 : 1)
            }
            .rotationEffect(rotation)
            .offset(y: offsetY * k)
    }

    private func eyeStyle(for emotion: OSKOEmotion) -> EyeStyle {
        switch emotion {
        case .idle:
            return EyeStyle(
                leftSize: CGSize(width: 4.5, height: 4.5),
                rightSize: CGSize(width: 4.5, height: 4.5),
                leftCornerRadius: 2.25,
                rightCornerRadius: 2.25,
                leftRotation: .zero,
                rightRotation: .zero,
                leftOffsetY: 0,
                rightOffsetY: 0,
                spacing: 4.5,
                opacity: 0.96,
                groupRotation: .zero
            )

        case .curious:
            return EyeStyle(
                leftSize: CGSize(width: 4.5, height: 5.0),
                rightSize: CGSize(width: 5.5, height: 6.0),
                leftCornerRadius: 2.5,
                rightCornerRadius: 3.0,
                leftRotation: .zero,
                rightRotation: .zero,
                leftOffsetY: 0.5,
                rightOffsetY: -0.5,
                spacing: 4.5,
                opacity: 1.0,
                groupRotation: .degrees(-6)
            )

        case .concentration:
            return EyeStyle(
                leftSize: CGSize(width: 4.5, height: 2.2),
                rightSize: CGSize(width: 4.5, height: 2.2),
                leftCornerRadius: 1.1,
                rightCornerRadius: 1.1,
                leftRotation: .zero,
                rightRotation: .zero,
                leftOffsetY: 0,
                rightOffsetY: 0,
                spacing: 4.0,
                opacity: 0.76,
                groupRotation: .zero
            )

        case .enthusiasm:
            return EyeStyle(
                leftSize: CGSize(width: 5.6, height: 5.6),
                rightSize: CGSize(width: 5.6, height: 5.6),
                leftCornerRadius: 2.8,
                rightCornerRadius: 2.8,
                leftRotation: .zero,
                rightRotation: .zero,
                leftOffsetY: -0.5,
                rightOffsetY: -0.5,
                spacing: 4.5,
                opacity: 1.0,
                groupRotation: .zero
            )

        case .empathy:
            return EyeStyle(
                leftSize: CGSize(width: 4.8, height: 3.6),
                rightSize: CGSize(width: 4.8, height: 3.6),
                leftCornerRadius: 1.8,
                rightCornerRadius: 1.8,
                leftRotation: .degrees(-8),
                rightRotation: .degrees(8),
                leftOffsetY: 0.5,
                rightOffsetY: 0.5,
                spacing: 4.5,
                opacity: 0.90,
                groupRotation: .zero
            )

        case .mischief:
            return EyeStyle(
                leftSize: CGSize(width: 4.8, height: 2.0),
                rightSize: CGSize(width: 5.0, height: 4.8),
                leftCornerRadius: 1.0,
                rightCornerRadius: 2.4,
                leftRotation: .degrees(6),
                rightRotation: .degrees(-6),
                leftOffsetY: 0.3,
                rightOffsetY: -0.3,
                spacing: 4.5,
                opacity: 1.0,
                groupRotation: .degrees(4)
            )

        case .surprise:
            return EyeStyle(
                leftSize: CGSize(width: 5.4, height: 6.8),
                rightSize: CGSize(width: 5.4, height: 6.8),
                leftCornerRadius: 2.7,
                rightCornerRadius: 2.7,
                leftRotation: .zero,
                rightRotation: .zero,
                leftOffsetY: -0.6,
                rightOffsetY: -0.6,
                spacing: 5.0,
                opacity: 1.0,
                groupRotation: .zero
            )

        case .sleepy:
            return EyeStyle(
                leftSize: CGSize(width: 6.2, height: 1.5),
                rightSize: CGSize(width: 6.2, height: 1.5),
                leftCornerRadius: 0.75,
                rightCornerRadius: 0.75,
                leftRotation: .zero,
                rightRotation: .zero,
                leftOffsetY: 1.0,
                rightOffsetY: 1.0,
                spacing: 4.0,
                opacity: 0.65,
                groupRotation: .zero
            )

        case .annoyed:
            return EyeStyle(
                leftSize: CGSize(width: 5.0, height: 2.0),
                rightSize: CGSize(width: 5.0, height: 2.0),
                leftCornerRadius: 0.8,
                rightCornerRadius: 0.8,
                leftRotation: .degrees(14),
                rightRotation: .degrees(-14),
                leftOffsetY: 0,
                rightOffsetY: 0,
                spacing: 4.0,
                opacity: 0.92,
                groupRotation: .zero
            )
        }
    }
}

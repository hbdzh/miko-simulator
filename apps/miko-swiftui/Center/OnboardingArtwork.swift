// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Decorative device imagery drawn with native shapes so it adapts to the
/// current appearance and never implies the state of an actual device.
struct OnboardingArtwork: View {
    let step: Int
    @Environment(\.colorScheme) private var colorScheme
    private var dark: Bool { colorScheme == .dark }

    var body: some View {
        ZStack {
            device
                .rotationEffect(.degrees(-3))
        }
        .frame(width: 420, height: 400)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private var device: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 34, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.30, green: 0.34, blue: 0.43), Color(red: 0.12, green: 0.15, blue: 0.21)], startPoint: .topLeading, endPoint: .bottomTrailing))
            RoundedRectangle(cornerRadius: 29, style: .continuous)
                .fill(LinearGradient(colors: [WbColor.chrome, WbColor.accentContainer], startPoint: .topLeading, endPoint: .bottomTrailing))
                .padding(6)
            VStack(spacing: 0) {
                Capsule().fill(Color(red: 0.12, green: 0.15, blue: 0.21)).frame(width: 45, height: 6).padding(.top, 15)
                Spacer()
                ZStack {
                    RoundedRectangle(cornerRadius: 19, style: .continuous)
                        .fill(.white.opacity(0.73)).frame(width: 68, height: 68)
                    Image(systemName: step == 0 ? "square.stack.3d.up" : "slider.horizontal.3")
                        .font(.system(size: 28, weight: .light)).foregroundStyle(WbColor.accentPressed)
                }
                Spacer()
                HStack(spacing: 8) {
                    ForEach(0..<4, id: \.self) { index in
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(.white.opacity(index == 1 ? 0.75 : 0.46)).frame(width: 25, height: 25)
                    }
                }
                .padding(.bottom, 19)
                Capsule().fill(Color.black.opacity(0.28)).frame(width: 48, height: 4).padding(.bottom, 12)
            }
            .padding(.horizontal, 12)
        }
        .frame(width: 170, height: 324)
        .overlay(RoundedRectangle(cornerRadius: 34, style: .continuous).strokeBorder(.white.opacity(0.24)))
        .shadow(color: .black.opacity(dark ? 0.18 : 0.12), radius: 12, y: 7)
    }

}

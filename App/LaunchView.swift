import SwiftUI

/// 启动页：黑底 + 金色缺口光环 + 圆角图标 + 「黑桃A♠」标题 + 三段加载指示
struct LaunchView: View {
    @State private var spin: Double = 0
    @State private var dash: Int = 0
    @State private var timer: Timer?

    private let accent = Color(red: 0.95, green: 0.78, blue: 0.38)     // 亮金
    private let accentDeep = Color(red: 0.72, green: 0.50, blue: 0.12) // 暗金

    var body: some View {
        ZStack {
            RadialGradient(
                gradient: Gradient(colors: [
                    Color(red: 0.10, green: 0.09, blue: 0.06),
                    Color(red: 0.05, green: 0.045, blue: 0.035),
                    Color(red: 0.01, green: 0.01, blue: 0.01)
                ]),
                center: .center,
                startRadius: 40,
                endRadius: 520
            )
            .ignoresSafeArea()

            RadialGradient(
                gradient: Gradient(colors: [
                    accent.opacity(0.16),
                    Color.clear
                ]),
                center: .init(x: 0.5, y: 0.42),
                startRadius: 10,
                endRadius: 270
            )
            .ignoresSafeArea()

            VStack(spacing: 26) {
                ZStack {
                    Circle()
                        .stroke(accentDeep.opacity(0.20), lineWidth: 3)
                        .frame(width: 142, height: 142)

                    Circle()
                        .trim(from: 0, to: 0.28)
                        .stroke(
                            AngularGradient(
                                gradient: Gradient(colors: [
                                    accent,
                                    accentDeep.opacity(0.05)
                                ]),
                                center: .center
                            ),
                            style: StrokeStyle(lineWidth: 3, lineCap: .round)
                        )
                        .frame(width: 142, height: 142)
                        .rotationEffect(.degrees(spin))

                    Image("Logo")
                        .resizable()
                        .scaledToFill()
                        .frame(width: 108, height: 108)
                        .clipShape(RoundedRectangle(cornerRadius: 27, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 27, style: .continuous)
                                .stroke(accent.opacity(0.55), lineWidth: 1)
                        )
                        .shadow(color: accent.opacity(0.30), radius: 20, y: 6)
                }

                VStack(spacing: 10) {
                    Text("黑桃A♠")
                        .font(.system(size: 34, weight: .heavy))
                        .foregroundStyle(
                            LinearGradient(colors: [accent, accentDeep],
                                           startPoint: .top,
                                           endPoint: .bottom)
                        )
                        .shadow(color: accent.opacity(0.40), radius: 12, y: 2)

                    Text("正在建立安全通道")
                        .font(.system(size: 14))
                        .foregroundColor(Color(red: 0.92, green: 0.88, blue: 0.78).opacity(0.55))
                }

                HStack(spacing: 10) {
                    ForEach(0..<3, id: \.self) { i in
                        Capsule()
                            .fill(dash == i ? accent : accentDeep.opacity(0.25))
                            .frame(width: 24, height: 4)
                    }
                }
                .padding(.top, 6)
            }
        }
        .onAppear {
            withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) {
                spin = 360
            }
            timer = Timer.scheduledTimer(withTimeInterval: 0.36, repeats: true) { _ in
                withAnimation(.easeInOut(duration: 0.22)) {
                    dash = (dash + 1) % 3
                }
            }
        }
        .onDisappear {
            timer?.invalidate()
            timer = nil
        }
    }
}

import SwiftUI

@main
struct ShanChaHuaApp: App {
    @State private var ready = false

    init() {
        // 子进程模式：命中就直接干活并退出，不进 UI
        #if !NOINJECT
        HelperMode.runIfNeeded()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                ContentView()
                    .opacity(ready ? 1 : 0)

                if !ready {
                    LaunchView()
                        .transition(.opacity)
                        .zIndex(1)
                }
            }
            .onAppear {
                // 只停 0.9s，界面立刻跟上，不再干等 2.4 秒
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                    withAnimation(.easeOut(duration: 0.28)) {
                        ready = true
                    }
                }
            }
        }
    }
}

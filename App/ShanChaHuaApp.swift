import SwiftUI

@main
struct ShanChaHuaApp: App {
    @State private var ready = false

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
                // 启动页只占 0.6s：先把界面亮出来，真实状态用轮询补上，不干等
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    withAnimation(.easeOut(duration: 0.25)) {
                        ready = true
                    }
                }
            }
        }
    }
}

import SwiftUI
import WebKit

/// 动态背景：WKWebView 跑 canvas 动画（纯黑底 + 两团缓慢游走的金色光晕 + 金色尘埃）
/// 优化：延后 0.35s 才真正加载、粒子 24、限 30fps、可随时暂停
struct WebBackground: UIViewRepresentable {

    /// 全局暂停开关：写入大文件 / 切到后台时停掉动画，避免抢 CPU
    static weak var live: WKWebView?
    static var paused = false
    static func pause() {
        paused = true
        live?.evaluateJavaScript("window.__paused = true; 0", completionHandler: nil)
    }
    static func resume() {
        guard paused else { return }
        paused = false
        live?.evaluateJavaScript("window.__paused = false; 0", completionHandler: nil)
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = false
        cfg.suppressesIncrementalRendering = true

        let web = WKWebView(frame: .zero, configuration: cfg)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.isUserInteractionEnabled = false
        web.scrollView.isScrollEnabled = false
        web.scrollView.backgroundColor = .clear
        web.scrollView.contentInsetAdjustmentBehavior = .never
        Self.live = web

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak web] in
            web?.loadHTMLString(Self.html, baseURL: nil)
        }
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static let html = """
    <!DOCTYPE html>
    <html>
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
    <style>
      html,body{margin:0;padding:0;height:100%;overflow:hidden;background:#04050a;}
      body::before{
        content:"";position:fixed;inset:0;
        background:
          radial-gradient(120% 80% at 50% -10%, rgba(110,150,232,0.20) 0%, rgba(4,5,10,0) 60%),
          linear-gradient(180deg,#080a12 0%,#05060c 50%,#030308 100%);
        z-index:0;
      }
      body::after{
        content:"";position:fixed;inset:0;
        background:radial-gradient(150% 110% at 50% 50%, rgba(0,0,0,0) 45%, rgba(0,0,0,0.55) 100%);
        z-index:2;pointer-events:none;
      }
      canvas{position:fixed;inset:0;width:100%;height:100%;display:block;z-index:1;}
    </style>
    </head>
    <body>
      <canvas id="c"></canvas>
      <script>
        var c = document.getElementById('c');
        var x = c.getContext('2d', {alpha: true, desynchronized: true});
        var dpr = Math.min(window.devicePixelRatio || 2, 2);
        var w = 0, h = 0, ps = [], orbs = [];
        var COUNT = 24;
        window.__paused = false;
        var last = 0, t0 = 0;

        function resize(){
          w = c.width  = Math.floor(window.innerWidth  * dpr);
          h = c.height = Math.floor(window.innerHeight * dpr);
        }

        function init(){
          ps = [];
          for (var i = 0; i < COUNT; i++) {
            ps.push({
              x: Math.random() * w,
              y: Math.random() * h,
              ph: Math.random() * 6.2832,
              sp: 0.12 + Math.random() * 0.22,
              r: (Math.random() * 1.5 + 0.7) * dpr,
              a: 0.35 + Math.random() * 0.45
            });
          }
        }

        function orb(cx, cy, rad, alpha){
          var g = x.createRadialGradient(cx, cy, 0, cx, cy, rad);
          g.addColorStop(0, 'rgba(120,170,240,' + alpha + ')');
          g.addColorStop(0.45, 'rgba(62,96,196,' + (alpha * 0.35) + ')');
          g.addColorStop(1, 'rgba(8,10,20,0)');
          x.fillStyle = g;
          x.beginPath();
          x.arc(cx, cy, rad, 0, 6.2832);
          x.fill();
        }

        function loop(t){
          requestAnimationFrame(loop);
          if (window.__paused) { last = t; return; }
          if (t - last < 33) return;   // 约 30fps
          last = t;
          if (!t0) t0 = t;
          var tt = (t - t0) / 1000;

          x.clearRect(0, 0, w, h);

          // 两团缓慢游走的金色光晕
          var R = Math.min(w, h) * 0.62;
          orb(w * (0.32 + 0.10 * Math.sin(tt * 0.10)), h * (0.24 + 0.06 * Math.cos(tt * 0.08)), R, 0.26);
          orb(w * (0.72 + 0.08 * Math.cos(tt * 0.09)), h * (0.82 + 0.05 * Math.sin(tt * 0.11)), R * 0.9, 0.20);

          // 金色尘埃：上下缓浮 + 横向漂移
          for (var i = 0; i < ps.length; i++) {
            var p = ps[i];
            var yy = p.y - (tt * p.sp * 14 * dpr) % (h + 40);
            if (yy < -20) yy += h + 40;
            var xx = p.x + Math.sin(tt * p.sp + p.ph) * 10 * dpr;
            var al = p.a * (0.55 + 0.45 * Math.sin(tt * (p.sp + 0.4) + p.ph));
            x.beginPath();
            x.arc(xx, yy, p.r, 0, 6.2832);
            x.fillStyle = 'rgba(128,180,242,' + al.toFixed(3) + ')';
            x.fill();
          }

          // 底部一条极淡的金线，压住画面
          x.beginPath();
          x.moveTo(0, h - 1);
          x.lineTo(w, h - 1);
          x.strokeStyle = 'rgba(80,130,214,0.12)';
          x.lineWidth = 1 * dpr;
          x.stroke();
        }

        resize(); init(); requestAnimationFrame(loop);
        window.addEventListener('resize', function(){ resize(); init(); });
      </script>
    </body>
    </html>
    """
}

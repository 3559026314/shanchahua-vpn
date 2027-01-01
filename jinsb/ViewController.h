//  ViewController.h
#import <UIKit/UIKit.h>

@interface ViewController : UIViewController       // storyboard placeholder
@end

@interface MainViewController : UIViewController
+ (instancetype)shared;                     // 一个 App 只有一份：快捷指令可能在有窗口之前就让它干活
- (BOOL)busy;
- (void)injectThen:(void (^)(void))done;    // 内核通道准备好之后调用 done（主线程）
@end

void jinsb_prepare(void (^done)(NSString *error));      // 启动时自动准备内核；error = nil 表示已就绪

// app log（Documents/jinsb_log.txt + 界面）
void app_log(const char *line);
NSString *app_log_text(void);
extern NSString *const AppLogDidChange;

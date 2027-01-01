//  SceneDelegate.m - 一个页面：应用列表。

#import "SceneDelegate.h"
#import "AppsUI.h"
#import "ViewController.h"
#import "Prefs.h"

@implementation SceneDelegate

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)connectionOptions {
    prefs_keep_copy();
    UINavigationController *root = [[UINavigationController alloc] initWithRootViewController:[AppsViewController new]];
    root.navigationBar.prefersLargeTitles = YES;
    self.window.rootViewController = root;
    // 内核那边没有界面，但它要在窗口起来之前就存在：快捷指令可能先让它干活
    [MainViewController.shared loadViewIfNeeded];
}

- (void)sceneDidDisconnect:(UIScene *)scene {
}

- (void)sceneDidBecomeActive:(UIScene *)scene {
}

- (void)sceneWillResignActive:(UIScene *)scene {
}

- (void)sceneWillEnterForeground:(UIScene *)scene {
}

- (void)sceneDidEnterBackground:(UIScene *)scene {
}

@end

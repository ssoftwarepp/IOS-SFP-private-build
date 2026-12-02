//
//  LogViewController.m
//  zxtouch
//
//  Created by Jason on 2021/1/16.
//

#import "LogViewController.h"
#include "Config.h"
#import "RuntimeLogs.h"

@interface LogViewController ()

@end

@implementation LogViewController
{
    NSTimer *refreshTimer;
    NSString *lastContent;
    NSString *lastLogSignature;
    dispatch_queue_t logQueue;
    BOOL isLoadingLogs;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    logQueue = dispatch_queue_create("com.zjx.zxtouch.log-view-reader", DISPATCH_QUEUE_SERIAL);
    _textView.isAccessibilityElement = NO;
    _textView.accessibilityElementsHidden = YES;
    [self refreshTextViewForce:YES];
    refreshTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(refrshTextView) userInfo:nil repeats:YES];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [refreshTimer invalidate];
    refreshTimer = nil;
}

- (void)dealloc {
    [refreshTimer invalidate];
    refreshTimer = nil;
}

- (NSString *)currentLogSignature {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *directory = ZXRuntimeLogDirectory();
    NSMutableString *sig = [NSMutableString string];
    NSArray<NSString *> *names = [[fm contentsOfDirectoryAtPath:directory error:nil] sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *name in names) {
        if (![name isEqualToString:@"output"] &&
            !([name hasPrefix:@"output-"] && [name hasSuffix:@".log"] && name.length == @"output-0000-00-00.log".length)) {
            continue;
        }
        NSDictionary *attrs = [fm attributesOfItemAtPath:[directory stringByAppendingPathComponent:name] error:nil];
        NSNumber *size = attrs[NSFileSize] ?: @0;
        NSDate *mtime = attrs[NSFileModificationDate];
        [sig appendFormat:@"%@:%llu:%.0f;", name, size.unsignedLongLongValue, mtime ? mtime.timeIntervalSince1970 : 0.0];
    }
    return sig;
}

- (void)refrshTextView
{
    [self refreshTextViewForce:NO];
}

- (void)refreshTextViewForce:(BOOL)force
{
    if (isLoadingLogs) return;
    isLoadingLogs = YES;
    NSString *previousSignature = lastLogSignature;
    __weak typeof(self) weakSelf = self;
    dispatch_async(logQueue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        NSString *signature = [strongSelf currentLogSignature];
        if (!force && previousSignature && [signature isEqualToString:previousSignature]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                strongSelf->isLoadingLogs = NO;
            });
            return;
        }
        NSString *content = ZXReadRuntimeLogs(65536);
        dispatch_async(dispatch_get_main_queue(), ^{
            strongSelf->isLoadingLogs = NO;
            strongSelf->lastLogSignature = signature;
            if (![content isEqualToString:strongSelf->lastContent])
            {
                strongSelf->_textView.text = content;
                strongSelf->lastContent = content;
                if (content.length > 0) {
                    NSRange bottom = NSMakeRange(content.length - 1, 1);
                    [strongSelf->_textView scrollRangeToVisible:bottom];
                }
            }
        });
    });
}
/*
#pragma mark - Navigation

// In a storyboard-based application, you will often want to do a little preparation before navigation
- (void)prepareForSegue:(UIStoryboardSegue *)segue sender:(id)sender {
    // Get the new view controller using [segue destinationViewController].
    // Pass the selected object to the new view controller.
}
*/

- (IBAction)clearButtonClick:(id)sender {
    NSError *err = nil;
    if (!ZXClearRuntimeLogs(&err))
    {
        NSLog(@"Error while clearing log. Error: %@", err);
        UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"错误"
                                       message:[NSString stringWithFormat:@"清空日志失败。错误信息：%@", err]
                                       preferredStyle:UIAlertControllerStyleAlert];
         
        UIAlertAction* defaultAction = [UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault
           handler:^(UIAlertAction * action) {}];
         
        [alert addAction:defaultAction];
        [self presentViewController:alert animated:YES completion:nil];
    }
    
    [self refreshTextViewForce:YES];
}


- (IBAction)doneButtonClick:(id)sender {
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

//
//  TableViewCellWithSwitch.h
//  IOS-SFP
//
//  IOS-SFP
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface TableViewCellWithSwitch : UITableViewCell
@property (weak, nonatomic) IBOutlet UILabel *title;
@property (weak, nonatomic) IBOutlet UISwitch *switchBtn;
@property (strong, nonatomic) UIImageView *iconView;


- (void)setTitleText:(NSString *)title;
- (void)setBtnInitStatus:(BOOL)status;

@end

NS_ASSUME_NONNULL_END

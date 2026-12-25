//
//  TableViewCellWithEntry.h
//  IOS-SFP
//
//  IOS-SFP
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface TableViewCellWithEntry : UITableViewCell
@property (weak, nonatomic) IBOutlet UILabel *title;
@property (weak, nonatomic) IBOutlet UILabel *subTitle;
@property (strong, nonatomic) UIImageView *iconView;
@property (weak, nonatomic) NSString *clickHandler;

@end

NS_ASSUME_NONNULL_END

//
//  MoreOptionsTableViewController.m
//  IOS-SFP
//
//  IOS-SFP
//

#import "MoreOptionsPopOverTableViewController.h"
#import "TableViewCellWithSingleButton.h"
#import "Util.h"
#import "PlaySettingsViewController.h"
#import "PlaySettingsNavigationController.h"
#import "Socket.h"
#import "../CloudUpdateHelper.h"

@interface MoreOptionsPopOverTableViewController ()
{
    NSString *currentFolder;
    ScriptListViewController* upperLevel;
    
}

@end

@implementation MoreOptionsPopOverTableViewController
@synthesize tableView;

- (UIModalPresentationStyle) adaptivePresentationStyleForPresentationController: (UIPresentationController * ) controller {
    return UIModalPresentationNone;
}


- (void)viewDidLoad {
    [super viewDidLoad];
    
    // Uncomment the following line to preserve selection between presentations.
    // self.clearsSelectionOnViewWillAppear = NO;
    
    // Uncomment the following line to display an Edit button in the navigation bar for this view controller.
    // self.navigationItem.rightBarButtonItem = self.editButtonItem;
    
    UINib *entryCellNib = [UINib nibWithNibName:@"TableViewCellWithSingleButton" bundle:nil];
    [tableView registerNib:entryCellNib forCellReuseIdentifier:@"SingleButtonCell"];
    
    int rows = [self tableView:tableView numberOfRowsInSection:0];
    self.preferredContentSize = CGSizeMake(300, rows*50);
    
    NSLog(@"script folder: %@", currentFolder);
}

- (void)changeName:(id)sender {
    if (!self->currentFolder)
    {
        [Util showAlertBoxWithOneOption:self title:NSLocalizedString(@"error", nil) message:NSLocalizedString(@"createFolderPathNotSet", nil) buttonString:@"确定"];
        return;
    }
    
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"文件夹名称"
                                                                    message:@"请输入文件夹名称"
                                                             preferredStyle:UIAlertControllerStyleAlert];

    UIAlertAction *submit = [UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault
                                                   handler:^(UIAlertAction * action) {
                                                       if (alert.textFields.count > 0) {
                                                           UITextField *textField = [alert.textFields firstObject];
                                                           NSString *cleanName = [[textField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lastPathComponent];
                                                           if ([cleanName length] != 0)
                                                           {

                                                               BOOL isDir;
                                                               NSError *err = nil;
                                                               NSFileManager *fileManager= [NSFileManager defaultManager];
                                                               NSString* extension = [self->currentFolder pathExtension];
                                                               if (extension.length && [[cleanName pathExtension] isEqualToString:extension]) {
                                                                   cleanName = [cleanName stringByDeletingPathExtension];
                                                               }
                                                               NSString *newName = extension.length ? [cleanName stringByAppendingPathExtension:extension] : cleanName;
                                                               NSString* newFolderPath = [[self->currentFolder stringByDeletingLastPathComponent] stringByAppendingPathComponent:newName];
                                                               if ([newFolderPath isEqualToString:self->currentFolder])
                                                               {
                                                                   [self dismissViewControllerAnimated:YES completion:nil];
                                                                   return;
                                                               }
                                                               if([fileManager fileExistsAtPath:newFolderPath isDirectory:&isDir])
                                                               {
                                                                   [Util showAlertBoxWithOneOption:self title:NSLocalizedString(@"error", nil) message:NSLocalizedString(@"createFolderAlreadyExists", nil) buttonString:@"确定"];
                                                               }
                                                               else
                                                               {
                                                                   [fileManager moveItemAtPath:self->currentFolder toPath:newFolderPath error:&err];
                                                                   if (err)
                                                                   {
                                                                       [Util showAlertBoxWithOneOption:self title:NSLocalizedString(@"error", nil) message:[NSString stringWithFormat:@"%@%@", NSLocalizedString(@"createFolderFailed", nil), err] buttonString:@"确定"];
                                                                       return;
                                                                   }
                                                                   self->currentFolder = newFolderPath;
                                                                   dispatch_async(dispatch_get_main_queue(), ^{
                                                                       [self->upperLevel refreshTable];
                                                                       [self dismissViewControllerAnimated:YES completion:nil];
                                                                   });
                                                               }
                                                               
                                                           }
                                                           else
                                                           {
                                                               [Util showAlertBoxWithOneOption:self title:NSLocalizedString(@"error", nil) message:NSLocalizedString(@"createFolderEmptyName", nil) buttonString:@"确定"];
                                                           }
                                                       }
                                                   }];
    UIAlertAction *cancel = [UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleDefault
                                                   handler:^(UIAlertAction * action) {}];

    [alert addAction:cancel];
    [alert addAction:submit];

    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        NSString *name = [self->currentFolder lastPathComponent];
        NSString *extension = [self->currentFolder pathExtension];
        textField.text = extension.length ? [name stringByDeletingPathExtension] : name;
        textField.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];

    [self presentViewController:alert animated:YES completion:nil];
}

- (void)changePlaySetting:(id)sender {
    UIStoryboard *sb = [UIStoryboard storyboardWithName:@"SettingPages" bundle:nil];
    PlaySettingsNavigationController *playSettingsViewController = [sb instantiateViewControllerWithIdentifier:@"PlaySettingsNavigationController"];
    
    [playSettingsViewController setPath:[currentFolder stringByStandardizingPath]];

    [self presentViewController:playSettingsViewController animated:YES completion:nil];
    
}

- (void)openScriptSettings:(id)sender {
    Socket *socket = [[Socket alloc] init];
    if ([socket connect:@"127.0.0.1" byPort:6000] != 0) {
        [Util showAlertBoxWithOneOption:self title:@"错误" message:@"服务未连接。" buttonString:@"确定"];
        return;
    }
    [socket send:[@"36" stringByAppendingString:currentFolder]];
    NSString *reply = [socket recv:1024];
    [socket close];
    if (![reply hasPrefix:@"0"]) {
        [Util showAlertBoxWithOneOption:self title:@"错误" message:reply.length ? reply : @"设置页未打开。" buttonString:@"确定"];
    } else {
        [self dismissViewControllerAnimated:YES completion:nil];
    }
}

- (void)deleteItem:(id)sender {
    if (!self->currentFolder.length) return;
    NSString *stdPath = [self->currentFolder stringByStandardizingPath];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"提示"
                                                                   message:[NSString stringWithFormat:@"确定删除「%@」吗？", stdPath.lastPathComponent]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction *ok = [UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        NSError *err = nil;
        if ([[NSFileManager defaultManager] removeItemAtPath:stdPath error:&err]) {
            ZXSetDaemonModeForBundle(stdPath, NO);
            dispatch_async(dispatch_get_main_queue(), ^{
                [self->upperLevel refreshTable];
                [self dismissViewControllerAnimated:YES completion:nil];
            });
            return;
        }
        ZXCloudSyncPerform(@{@"action": @"delete", @"bundle_path": stdPath}, ^(NSDictionary *res) {
            if ([res[@"ok"] boolValue]) {
                ZXSetDaemonModeForBundle(stdPath, NO);
                [self->upperLevel refreshTable];
                [self dismissViewControllerAnimated:YES completion:nil];
            } else {
                NSString *msg = res[@"error"] ?: err.localizedDescription ?: @"未知错误";
                [Util showAlertBoxWithOneOption:self
                                          title:@"错误"
                                        message:[NSString stringWithFormat:@"删除失败：%@", msg]
                                   buttonString:@"确定"];
            }
        });
    }];
    UIAlertAction *cancel = [UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil];
    [alert addAction:cancel];
    [alert addAction:ok];
    [self presentViewController:alert animated:YES completion:nil];
}

- (id)initWithFolderPath:(NSString *)path
{
    self = [super initWithNibName:@"MoreOptionsPopOverTableViewController" bundle:nil];
    if (self) {
        currentFolder = [path stringByStandardizingPath];
    }
    return self;
}

- (void)moveFromFolder:(NSString*)source to:(NSString*)dest {
    NSError *error = nil;
    [[NSFileManager defaultManager] moveItemAtPath:source toPath:dest error:&error];
    if (error) {
        [Util showAlertBoxWithOneOption:self title:@"错误" message:[NSString stringWithFormat:@"移动文件失败。错误：%@",error] buttonString:@"确定"];
    }
}

- (void)setUpperLevelViewController:(ScriptListViewController*)vc{
    upperLevel = vc;
}

#pragma mark - Table view data source

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if ([[currentFolder pathExtension] isEqualToString:@"bdl"])
    {
        NSFileManager *fm = [NSFileManager defaultManager];
        BOOL hasUI = [fm fileExistsAtPath:[currentFolder stringByAppendingPathComponent:@"index.html"]] ||
                     [fm fileExistsAtPath:[currentFolder stringByAppendingPathComponent:@"ui.json"]];
        return hasUI ? 4 : 3;
    }
    else
    {
        return 2;
    }
}


- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cellID = @"SingleButtonCell";

    TableViewCellWithSingleButton *cell = [tableView dequeueReusableCellWithIdentifier:cellID];
    
    //判断队列里面是否有这个cell 没有自己创建，有直接使用
    if (cell == nil) {
        //没有,创建一个
        NSLog(@"create a setting cell switch");
        cell = [[TableViewCellWithSingleButton alloc]initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cellID];
    }
    cell.button.titleLabel.font = [UIFont systemFontOfSize:21];
    [cell.button removeTarget:nil action:NULL forControlEvents:UIControlEventAllEvents];
    [cell.button setTitleColor:UIColor.systemBlueColor forState:UIControlStateNormal];

    BOOL isBdl = [[currentFolder pathExtension] isEqualToString:@"bdl"];
    BOOL hasSettings = isBdl && (
        [[NSFileManager defaultManager] fileExistsAtPath:[currentFolder stringByAppendingPathComponent:@"index.html"]] ||
        [[NSFileManager defaultManager] fileExistsAtPath:[currentFolder stringByAppendingPathComponent:@"ui.json"]]
    );
    NSInteger deleteRow = isBdl ? (hasSettings ? 3 : 2) : 1;

    if (indexPath.row == 0)
    {
        [cell setButtonText:NSLocalizedString(@"rename", nil)];
        
        [cell.button addTarget:self
              action:@selector(changeName:)
              forControlEvents:UIControlEventTouchUpInside];
    }
    else if (isBdl && indexPath.row == 1)
    {
        [cell setButtonText:NSLocalizedString(@"playSettings", nil)];
        
        [cell.button addTarget:self
              action:@selector(changePlaySetting:)
              forControlEvents:UIControlEventTouchUpInside];
    }
    else if (hasSettings && indexPath.row == 2)
    {
        [cell setButtonText:@"脚本设置"];
        [cell.button addTarget:self action:@selector(openScriptSettings:) forControlEvents:UIControlEventTouchUpInside];
    }
    else if (indexPath.row == deleteRow)
    {
        [cell setButtonText:@"删除脚本"];
        [cell.button setTitleColor:UIColor.systemRedColor forState:UIControlStateNormal];
        [cell.button addTarget:self action:@selector(deleteItem:) forControlEvents:UIControlEventTouchUpInside];
    }
    return cell;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath
{
    return 50;
}

/*
// Override to support conditional editing of the table view.
- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    // Return NO if you do not want the specified item to be editable.
    return YES;
}
*/

/*
// Override to support editing the table view.
- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle == UITableViewCellEditingStyleDelete) {
        // Delete the row from the data source
        [tableView deleteRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationFade];
    } else if (editingStyle == UITableViewCellEditingStyleInsert) {
        // Create a new instance of the appropriate class, insert it into the array, and add a new row to the table view
    }   
}
*/

/*
// Override to support rearranging the table view.
- (void)tableView:(UITableView *)tableView moveRowAtIndexPath:(NSIndexPath *)fromIndexPath toIndexPath:(NSIndexPath *)toIndexPath {
}
*/

/*
// Override to support conditional rearranging of the table view.
- (BOOL)tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)indexPath {
    // Return NO if you do not want the item to be re-orderable.
    return YES;
}
*/

/*
#pragma mark - Table view delegate

// In a xib-based application, navigation from a table can be handled in -tableView:didSelectRowAtIndexPath:
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    // Navigation logic may go here, for example:
    // Create the next view controller.
    <#DetailViewController#> *detailViewController = [[<#DetailViewController#> alloc] initWithNibName:<#@"Nib name"#> bundle:nil];
    
    // Pass the selected object to the new view controller.
    
    // Push the view controller.
    [self.navigationController pushViewController:detailViewController animated:YES];
}
*/

/*
#pragma mark - Navigation

// In a storyboard-based application, you will often want to do a little preparation before navigation
- (void)prepareForSegue:(UIStoryboardSegue *)segue sender:(id)sender {
    // Get the new view controller using [segue destinationViewController].
    // Pass the selected object to the new view controller.
}
*/

@end

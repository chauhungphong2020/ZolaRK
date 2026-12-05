#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

FOUNDATION_EXPORT void ZFGInstall(void);
FOUNDATION_EXPORT BOOL ZFGIsEnabled(void);
FOUNDATION_EXPORT void ZFGSetEnabled(BOOL enabled);
FOUNDATION_EXPORT void ZFGOpenSettings(UIViewController *presentingViewController);

#ifdef __cplusplus
}
#endif

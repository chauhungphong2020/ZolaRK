#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

FOUNDATION_EXPORT void ZCRInstall(void);
FOUNDATION_EXPORT BOOL ZCRIsEnabled(void);
FOUNDATION_EXPORT void ZCRSetEnabled(BOOL enabled);
FOUNDATION_EXPORT void ZCROpenSettings(UIViewController *presentingViewController);

#ifdef __cplusplus
}
#endif

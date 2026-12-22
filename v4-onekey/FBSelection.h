#import <Foundation/Foundation.h>
#import <objc/runtime.h>

// A->B->A is a new visit. A key comparison alone would admit old callbacks.
static char fbVisitKey;
static NSObject *fbNewVisit(id overlay){
 NSObject *visit=[NSObject new];
 objc_setAssociatedObject(overlay,&fbVisitKey,visit,OBJC_ASSOCIATION_RETAIN);
 return visit;
}
static BOOL fbStillVisiting(id overlay,NSObject *visit){
 return overlay && visit && objc_getAssociatedObject(overlay,&fbVisitKey)==visit;
}

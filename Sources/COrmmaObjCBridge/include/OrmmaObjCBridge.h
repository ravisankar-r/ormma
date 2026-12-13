#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `block` inside an Objective-C `@try/@catch` so uncaught NSExceptions from PDFKit
/// or AppKit importers (e.g. malformed PDFs) cannot abort the host process.
BOOL OrmmaObjCTry(void (NS_NOESCAPE ^block)(void), NSString * _Nullable * _Nullable outErrorMessage);

NS_ASSUME_NONNULL_END

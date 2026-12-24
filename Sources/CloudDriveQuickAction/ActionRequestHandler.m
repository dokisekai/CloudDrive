#import <Cocoa/Cocoa.h>
#import <FileProvider/FileProvider.h>

@protocol CloudDriveQuickSyncXPC
- (void)toggleSyncWithReply:(void (^)(NSError *error))reply;
@end

@interface CloudDriveQuickActionPrincipal : NSObject <NSExtensionRequestHandling>
@property(nonatomic, strong) NSXPCConnection *connection;
@property(nonatomic, assign) BOOL finished;
@end

@implementation CloudDriveQuickActionPrincipal
- (instancetype)init {
    self = [super init];
    if (self) NSLog(@"[CloudDriveQuickAction] Objective-C principal initialized");
    return self;
}
- (void)finish:(NSExtensionContext *)context error:(NSError *)error {
    @synchronized (self) {
        if (self.finished) return;
        self.finished = YES;
    }
    NSLog(@"[CloudDriveQuickAction] Request finished: %@ code=%ld", error ? error.domain : @"success", (long)error.code);
    [self.connection invalidate];
    if (error) [context cancelRequestWithError:error];
    else [context completeRequestReturningItems:context.inputItems completionHandler:nil];
}
- (NSError *)failure:(NSString *)message {
    return [NSError errorWithDomain:NSCocoaErrorDomain code:NSFeatureUnsupportedError userInfo:@{NSLocalizedDescriptionKey:[[NSBundle bundleForClass:[self class]] localizedStringForKey:message value:message table:nil]}];
}
- (void)beginRequestWithExtensionContext:(NSExtensionContext *)context {
    NSLog(@"[CloudDriveQuickAction] Request started");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [self finish:context error:[self failure:@"The sync operation did not return in time. Check CloudDrive before retrying."]];
    });
    NSMutableArray<NSItemProvider *> *attachments = [NSMutableArray array];
    for (id value in context.inputItems) {
        if ([value isKindOfClass:NSExtensionItem.class]) {
            [attachments addObjectsFromArray:((NSExtensionItem *)value).attachments ?: @[]];
        }
    }
    NSLog(@"[CloudDriveQuickAction] Inputs=%lu attachments=%lu", (unsigned long)context.inputItems.count, (unsigned long)attachments.count);
    for (NSItemProvider *attachment in attachments) {
        NSLog(@"[CloudDriveQuickAction] Offered types: %@", [attachment.registeredTypeIdentifiers componentsJoinedByString:@","]);
    }
    if (attachments.count != 1) {
        [self finish:context error:[self failure:@"Select one file in a CloudDrive mounted library."]]; return;
    }
    NSItemProvider *selected = attachments.firstObject;
    if ([selected hasItemConformingToTypeIdentifier:@"public.file-url"]) {
        [selected loadItemForTypeIdentifier:@"public.file-url" options:nil completionHandler:^(id<NSSecureCoding> value, NSError *error) {
            NSURL *url = nil;
            if ([(id)value isKindOfClass:NSURL.class]) url = (NSURL *)value;
            else if ([(id)value isKindOfClass:NSData.class]) url = [[NSURL alloc] initWithDataRepresentation:(NSData *)value relativeToURL:nil];
            if (error || !url.isFileURL) { [self finish:context error:error ?: [self failure:@"No selected file URL."]]; return; }
            [self handleURL:url context:context];
        }];
        return;
    }
    // Finder may advertise the selected file's content UTI, not public.file-url.
    // Only accept an original, in-place URL; never toggle a temporary copy.
    NSString *type = selected.registeredTypeIdentifiers.firstObject;
    if (!type) { [self finish:context error:[self failure:@"No selected file representation."]]; return; }
    [selected loadInPlaceFileRepresentationForTypeIdentifier:type completionHandler:^(NSURL *url, BOOL inPlace, NSError *error) {
        NSLog(@"[CloudDriveQuickAction] In-place file representation: %@", inPlace ? @"yes" : @"no");
        if (error || !url.isFileURL || !inPlace) {
            [self finish:context error:error ?: [self failure:@"Finder did not provide the original file location."]]; return;
        }
        [self handleURL:url context:context];
    }];
}
- (void)handleURL:(NSURL *)url context:(NSExtensionContext *)context {
    NSLog(@"[CloudDriveQuickAction] Selected URL resolved");
    BOOL scoped = [url startAccessingSecurityScopedResource];
    [NSFileManager.defaultManager getFileProviderServicesForItemAtURL:url completionHandler:^(NSDictionary<NSFileProviderServiceName,NSFileProviderService *> *services, NSError *serviceError) {
        NSLog(@"[CloudDriveQuickAction] Provider services returned");
        NSFileProviderService *service = services[@"net.aabg.CloudDrive.quickSync"];
        if (!service) {
            if (scoped) [url stopAccessingSecurityScopedResource];
            [self finish:context error:serviceError ?: [self failure:@"The selected item is not in a CloudDrive library."]]; return;
        }
        [service getFileProviderConnectionWithCompletionHandler:^(NSXPCConnection *connection, NSError *connectionError) {
            if (scoped) [url stopAccessingSecurityScopedResource];
            if (!connection) { [self finish:context error:connectionError ?: [self failure:@"CloudDrive service unavailable."]]; return; }
            NSLog(@"[CloudDriveQuickAction] Provider connection returned");
            self.connection = connection;
            [connection setCodeSigningRequirement:@"anchor apple generic and identifier \"net.aabg.CloudDrive.CloudDriveFileProvider\" and certificate leaf[subject.OU] = \"5M96Q46T25\""];
            connection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(CloudDriveQuickSyncXPC)];
            connection.interruptionHandler = ^{ [self finish:context error:[self failure:@"Provider connection interrupted."]]; };
            connection.invalidationHandler = ^{ [self finish:context error:[self failure:@"Provider connection closed."]]; };
            [connection resume];
            id<CloudDriveQuickSyncXPC> proxy = [connection remoteObjectProxyWithErrorHandler:^(NSError *xpcError) { [self finish:context error:xpcError]; }];
            [proxy toggleSyncWithReply:^(NSError *toggleError) { [self finish:context error:toggleError]; }];
        }];
    }];
}

@end

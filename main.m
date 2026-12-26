#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <AuthenticationServices/AuthenticationServices.h>
#import <CommonCrypto/CommonDigest.h>

static NSString *base64url(NSData *data) {
    return [[[[data base64EncodedStringWithOptions:0] stringByReplacingOccurrencesOfString:@"+" withString:@"-"] stringByReplacingOccurrencesOfString:@"/" withString:@"_"] stringByReplacingOccurrencesOfString:@"=" withString:@""];
}
static NSString *randomString(void) {
    unsigned char bytes[48];
    arc4random_buf(bytes,sizeof bytes);
    return base64url([NSData dataWithBytes:bytes length:sizeof bytes]);
}

@interface Relay : UIViewController <UIApplicationDelegate,WKScriptMessageHandler,ASWebAuthenticationPresentationContextProviding,WKNavigationDelegate>
@property(strong,nonatomic) UIWindow *window;
@property(strong) WKWebView *web;
@property(strong) ASWebAuthenticationSession *auth;
@property(strong) NSURLSession *session;
@end
@implementation Relay
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    self.session=[NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration];
    self.window=[[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController=self;
    self.window.overrideUserInterfaceStyle=UIUserInterfaceStyleDark;
    [self.window makeKeyAndVisible];
    return YES;
}
- (void)loadView {
    WKWebViewConfiguration *config=[WKWebViewConfiguration new];
    config.websiteDataStore=WKWebsiteDataStore.nonPersistentDataStore;
    [config.userContentController addScriptMessageHandler:self name:@"relay"];
    self.web=[[WKWebView alloc] initWithFrame:CGRectZero configuration:config];
    self.web.navigationDelegate=self;
    self.web.scrollView.contentInsetAdjustmentBehavior=UIScrollViewContentInsetAdjustmentNever;
    self.web.opaque=NO;
    self.web.backgroundColor=UIColor.blackColor;
    self.view=self.web;
    NSURL *url=[NSBundle.mainBundle URLForResource:@"index" withExtension:@"html"];
    [self.web loadFileURL:url allowingReadAccessToURL:url.URLByDeletingLastPathComponent];
}
- (void)webView:(WKWebView *)web decidePolicyForNavigationAction:(WKNavigationAction *)action decisionHandler:(void (^)(WKNavigationActionPolicy))handler {
    handler(action.request.URL.isFileURL ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
}
- (void)webViewWebContentProcessDidTerminate:(WKWebView *)web { [web reload]; }
- (ASPresentationAnchor)presentationAnchorForWebAuthenticationSession:(ASWebAuthenticationSession *)session {return self.window;}
- (void)login:(NSDictionary *)body completion:(void (^)(id))done {
    NSString *state=randomString(), *verifier=randomString();
    unsigned char hash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(verifier.UTF8String,(CC_LONG)verifier.length,hash);
    NSString *challenge=base64url([NSData dataWithBytes:hash length:sizeof hash]);
    NSURLComponents *url=[NSURLComponents componentsWithString:@"https://accounts.spotify.com/authorize"];
    NSDictionary *params=@{@"client_id":body[@"client"],@"response_type":@"code",@"redirect_uri":@"relaymix-ios://callback",@"code_challenge_method":@"S256",@"code_challenge":challenge,@"state":state,@"scope":body[@"scope"],@"show_dialog":@"true"};
    NSMutableArray *query=[NSMutableArray array];
    for(NSString *key in params) [query addObject:[NSURLQueryItem queryItemWithName:key value:params[key]]];
    url.queryItems=query;
    self.auth=[[ASWebAuthenticationSession alloc] initWithURL:url.URL callbackURLScheme:@"relaymix-ios" completionHandler:^(NSURL *callback,NSError *error){
        self.auth=nil;
        if(error || ![callback.host isEqual:@"callback"] || ![callback.scheme isEqual:@"relaymix-ios"]){done(@{@"error":@"Вход отменён"});return;}
        NSMutableDictionary *values=[NSMutableDictionary dictionary];
        for(NSURLQueryItem *part in [NSURLComponents componentsWithURL:callback resolvingAgainstBaseURL:NO].queryItems)
            if(part.value) values[part.name]=part.value;
        if(![state isEqual:values[@"state"]] || !values[@"code"]){done(@{@"error":@"Spotify не подтвердил вход"});return;}
        done(@{@"code":values[@"code"],@"verifier":verifier});
    }];
    self.auth.presentationContextProvider=self;
    self.auth.prefersEphemeralWebBrowserSession=YES;
    if(![self.auth start])done(@{@"error":@"Не удалось открыть вход"});
}
- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message {
    if(!message.frameInfo.mainFrame || !self.web.URL.isFileURL)return;
    NSDictionary *b=message.body;
    void (^done)(id)=^(id value){
        dispatch_async(dispatch_get_main_queue(),^{
            [self.web callAsyncJavaScript:@"window.receive(seq,result)" arguments:@{@"seq":b[@"seq"],@"result":value} inFrame:nil inContentWorld:WKContentWorld.pageWorld completionHandler:nil];
        });
    };
    NSString *op=b[@"op"];
    if([op isEqual:@"login"]){[self login:b completion:done];return;}
    if([op isEqual:@"awake"]){UIApplication.sharedApplication.idleTimerDisabled=[b[@"on"] boolValue];done(@1);return;}
    if([op isEqual:@"store"]){
        NSUserDefaults *db=NSUserDefaults.standardUserDefaults;
        if(b[@"data"]) [db setObject:b[@"data"] forKey:@"progress"];
        done([db stringForKey:@"progress"] ?: @"{}");return;
    }
    NSURL *url=[NSURL URLWithString:b[@"url"]];
    BOOL token=[url.absoluteString isEqual:@"https://accounts.spotify.com/api/token"];
    if(!token && ![url.absoluteString hasPrefix:@"https://api.spotify.com/v1/"]){done(@{@"error":@"Недопустимый адрес"});return;}
    NSMutableURLRequest *r=[NSMutableURLRequest requestWithURL:url];
    r.HTTPMethod=b[@"method"];
    if(!token)[r setValue:[@"Bearer " stringByAppendingString:b[@"access"]] forHTTPHeaderField:@"Authorization"];
    if(b[@"body"]){
        [r setValue:token ? @"application/x-www-form-urlencoded" : @"application/json" forHTTPHeaderField:@"Content-Type"];
        r.HTTPBody=[b[@"body"] dataUsingEncoding:NSUTF8StringEncoding];
    }
    [[self.session dataTaskWithRequest:r completionHandler:^(NSData *data, NSURLResponse *response, NSError *error){
        if(error){done(@{@"error":error.localizedDescription});return;}
        NSHTTPURLResponse *http=(id)response;
        id json=data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        done(@{@"status":@(http.statusCode),@"retry":[http valueForHTTPHeaderField:@"Retry-After"] ?: @"", @"data":json ?: @{}});
    }] resume];
}
@end
int main(int argc,char **argv){
    @autoreleasepool {return UIApplicationMain(argc,argv,nil,NSStringFromClass(Relay.class));}
}

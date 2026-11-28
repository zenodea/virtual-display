// Minimal virtual display for macOS, using Apple's private CGVirtualDisplay API
// (the same one BetterDisplay and DeskPad use). The display exists while this runs.
// Usage: ./virtualdisplay [width] [height] [refresh] [scale]   e.g. ./virtualdisplay 1920 1280 60 2
// Default is 1920x1280, a 3:2 shape like the Framework Laptop 13 screen.
// scale 2 (default) is HiDPI: the desktop is laid out as width x height but drawn with twice
// the pixels in each direction, so text is sharp. scale 1 turns that off (lighter stream).
// Esc: quit Sunshine, then remove the display.
// Ctrl+C, kill, or closing the terminal: remove the display and restart Sunshine.
// Build: make
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <termios.h>
#import <unistd.h>

@interface CGVirtualDisplayDescriptor : NSObject
@property(retain, nonatomic) dispatch_queue_t queue;
@property(retain, nonatomic) NSString *name;
@property(nonatomic) unsigned int maxPixelsHigh;
@property(nonatomic) unsigned int maxPixelsWide;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) unsigned int serialNum;
@property(nonatomic) unsigned int productID;
@property(nonatomic) unsigned int vendorID;
@property(copy, nonatomic) void (^terminationHandler)(id, id);
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property(retain, nonatomic) NSArray *modes;
@property(nonatomic) unsigned int hiDPI;
@end

@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property(readonly, nonatomic) unsigned int displayID;
@end

// Kept in globals so they stay alive for the whole run (main never returns).
static CGVirtualDisplay *display;
static dispatch_source_t sources[4];
static dispatch_group_t startup; // busy while the startup restart of Sunshine is running

// Positions of the other displays before we moved them, so quitting can restore them.
static CGDirectDisplayID saved_ids[16];
static CGPoint saved_origins[16];
static uint32_t saved_count = 0;

// Quit Sunshine and wait until it has fully exited (it can take ~10 s).
#define STOP_SUNSHINE \
  "pkill -x Sunshine; " \
  "for i in $(seq 1 40); do pgrep -x Sunshine >/dev/null || break; sleep 0.5; done; " \
  "pkill -9 -x Sunshine"
#define RESTART_SUNSHINE STOP_SUNSHINE "; open -a Sunshine"

// Terminal settings from before we turned off line buffering, put back on exit.
static struct termios saved_term;
static void restore_term(void) { tcsetattr(STDIN_FILENO, TCSANOW, &saved_term); }

int main(int argc, const char *argv[]) {
  @autoreleasepool {
    int w = argc > 1 ? atoi(argv[1]) : 1920;
    int h = argc > 2 ? atoi(argv[2]) : 1280;
    double hz = argc > 3 ? atof(argv[3]) : 60;
    int scale = argc > 4 ? atoi(argv[4]) : 2;
    if (w < 1 || h < 1 || hz < 1 || (scale != 1 && scale != 2)) {
      fprintf(stderr, "usage: %s [width] [height] [refresh] [scale 1 or 2]   e.g. %s 1920 1280 60 2\n", argv[0], argv[0]);
      return 2;
    }

    CGVirtualDisplayDescriptor *d = [CGVirtualDisplayDescriptor new];
    d.queue = dispatch_get_main_queue();
    d.name = @"Sunshine Virtual Display";
    d.maxPixelsWide = w * scale;
    d.maxPixelsHigh = h * scale;
    d.sizeInMillimeters = CGSizeMake(w * 25.4 / 110, h * 25.4 / 110); // ~110 points per inch
    d.vendorID = 0xEEEE; d.productID = 0x1234; d.serialNum = 0x0001;
    d.terminationHandler = ^(id a, id b) { fprintf(stderr, "virtual display terminated\n"); exit(1); };

    display = [[CGVirtualDisplay alloc] initWithDescriptor:d];
    if (!display) { fprintf(stderr, "failed to create virtual display\n"); return 1; }

    CGVirtualDisplaySettings *s = [CGVirtualDisplaySettings new];
    s.hiDPI = scale == 2;
    s.modes = @[[[CGVirtualDisplayMode alloc] initWithWidth:w height:h refreshRate:hz]];
    if (![display applySettings:s]) { fprintf(stderr, "failed to apply settings\n"); return 1; }

    // Keep displays and the system awake while running (replaces caffeinate).
    IOPMAssertionID a1, a2;
    IOPMAssertionCreateWithName(kIOPMAssertionTypeNoDisplaySleep, kIOPMAssertionLevelOn, CFSTR("virtualdisplay"), &a1);
    IOPMAssertionCreateWithName(kIOPMAssertionTypeNoIdleSleep, kIOPMAssertionLevelOn, CFSTR("virtualdisplay"), &a2);

    printf("Virtual display %dx%d@%.0fHz (%dx%d pixels) created, displayID=%u. Esc to stop Sunshine and remove it.\n",
           w, h, hz, w * scale, h * scale, display.displayID);

    // Make the virtual display the main display (the one at 0,0), because Sunshine on macOS
    // maps mouse input as if the streamed display sits at 0,0. Remember the old layout so
    // quitting can put it back.
    CGDirectDisplayID vid = display.displayID;
    startup = dispatch_group_create();

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
      CGDirectDisplayID ids[16];
      uint32_t n = 0;
      CGGetActiveDisplayList(16, ids, &n);
      CGRect vb = CGDisplayBounds(vid);
      if (CGRectIsEmpty(vb)) { fprintf(stderr, "virtual display not active (mirrored?), not moving it\n"); return; }

      CGDisplayConfigRef cfg;
      CGBeginDisplayConfiguration(&cfg);

      // Pick the mode with the pixel count we want; macOS may start on the non-HiDPI one.
      NSDictionary *opt = @{(__bridge id)kCGDisplayShowDuplicateLowResolutionModes: @YES};
      NSArray *modes = CFBridgingRelease(CGDisplayCopyAllDisplayModes(vid, (__bridge CFDictionaryRef)opt));
      BOOL found = NO;
      for (id m in modes) {
        CGDisplayModeRef mode = (__bridge CGDisplayModeRef)m;
        if (CGDisplayModeGetWidth(mode) == (size_t)w && CGDisplayModeGetHeight(mode) == (size_t)h &&
            CGDisplayModeGetPixelWidth(mode) == (size_t)(w * scale)) {
          CGConfigureDisplayWithDisplayMode(cfg, vid, mode, NULL);
          found = YES;
          break;
        }
      }
      if (!found) fprintf(stderr, "no %dx%d mode with %dx%d pixels found, keeping the default mode\n", w, h, w * scale, h * scale);

      for (uint32_t i = 0; i < n; i++) {
        CGRect b = CGDisplayBounds(ids[i]);
        if (ids[i] != vid) { saved_ids[saved_count] = ids[i]; saved_origins[saved_count] = b.origin; saved_count++; }
        // Shift every display by the same amount so the arrangement is kept and the virtual one lands at 0,0.
        CGConfigureDisplayOrigin(cfg, ids[i], (int32_t)(b.origin.x - vb.origin.x), (int32_t)(b.origin.y - vb.origin.y));
      }
      CGError err = CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
      if (err) fprintf(stderr, "could not make virtual display main (error %d)\n", err);
      else printf("Virtual display is now the main display.\n");

      // Sunshine remembers the main display only when it starts, so restart it now that ours is main.
      dispatch_group_enter(startup);
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        printf("Restarting Sunshine...\n");
        system(RESTART_SUNSHINE);
        printf("Sunshine started. Ready to connect.\n");
        dispatch_group_leave(startup);
      });
    });

    // stop_sunshine YES (Esc): quit Sunshine first and leave it closed.
    // stop_sunshine NO (Ctrl+C, kill, terminal closed): restart Sunshine afterwards so it picks the real display again.
    void (^quit)(BOOL) = ^(BOOL stop_sunshine) {
      // If the startup restart is still running, let it finish, or it would reopen Sunshine after we stop it.
      if (dispatch_group_wait(startup, DISPATCH_TIME_NOW) != 0) {
        printf("\nWaiting for Sunshine to finish starting...\n");
        dispatch_group_wait(startup, DISPATCH_TIME_FOREVER);
      }
      if (stop_sunshine) {
        printf("\nStopping Sunshine...\n");
        system(STOP_SUNSHINE);
        printf("Sunshine stopped.\n");
      }
      if (saved_count > 0) {
        CGDisplayConfigRef cfg;
        CGBeginDisplayConfiguration(&cfg);
        for (uint32_t i = 0; i < saved_count; i++)
          CGConfigureDisplayOrigin(cfg, saved_ids[i], (int32_t)saved_origins[i].x, (int32_t)saved_origins[i].y);
        CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
        printf("\nRestored previous display layout.\n");
      }
      if (!stop_sunshine) {
        printf("Restarting Sunshine in the background.\n");
        // trap '' HUP: keep going even when the terminal that started us is being closed.
        system("(trap '' HUP; sleep 1; " RESTART_SUNSHINE ") >/dev/null 2>&1 &");
      }
      exit(0); // exiting removes the virtual display
    };

    // SIGINT is Ctrl+C, SIGTERM is kill, SIGHUP is the terminal window being closed.
    int sigs[3] = {SIGINT, SIGTERM, SIGHUP};
    for (int i = 0; i < 3; i++) {
      signal(sigs[i], SIG_IGN);
      sources[i] = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, sigs[i], 0, dispatch_get_main_queue());
      dispatch_source_set_event_handler(sources[i], ^{ quit(NO); });
      dispatch_resume(sources[i]);
    }

    // Esc key: read single key presses from the terminal (no Enter needed, Ctrl+C still works).
    if (isatty(STDIN_FILENO)) {
      tcgetattr(STDIN_FILENO, &saved_term);
      atexit(restore_term);
      struct termios raw = saved_term;
      raw.c_lflag &= ~(ICANON | ECHO);
      tcsetattr(STDIN_FILENO, TCSANOW, &raw);
      sources[3] = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, STDIN_FILENO, 0, dispatch_get_main_queue());
      dispatch_source_set_event_handler(sources[3], ^{
        char buf[16];
        ssize_t len = read(STDIN_FILENO, buf, sizeof buf);
        // A lone byte 27 is Esc; arrow keys send 27 plus more bytes, so they are ignored.
        if (len == 1 && buf[0] == 27) quit(YES);
      });
      dispatch_resume(sources[3]);
    }

    dispatch_main();
  }
}

#include "Touch.h"
#include "Common.h"
#include "DeviceControl.h"
#include "Screen.h"
#include "AlertBox.h"
#include "Task.h"
#include <math.h>
#include <stdlib.h>
#include <unistd.h>

#define TOUCH_SENDER_ID_PLIST_FILE_NAME @"senderid.plist"

#define MAX_FINGER_INDEX 20

#define NOT_VALID 0
#define VALID 1
#define VALID_AT_NEXT_APPEND 2

#define EVENT_VALID_INDEX 0
#define EVENT_TYPE_INDEX 1
#define EVENT_X_INDEX 2
#define EVENT_Y_INDEX 3

// device screen size
static CGFloat device_screen_width = 0;
static CGFloat device_screen_height = 0;

IOHIDEventSystemClientRef ioHIDEventSystemForSenderID = NULL;

// touch event sender id
unsigned long long int senderID = 0x0;


// valid type x y
static int eventsToAppend[MAX_FINGER_INDEX][4];
static void appendChildEvent(IOHIDEventRef parent, int type, int index, float x, float y);

static dispatch_queue_t zxTouchDispatchQueue(void)
{
    static dispatch_queue_t queue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        queue = dispatch_queue_create("com.iossfp.springboard.touch-dispatch", attr);
    });
    return queue;
}

static void zxEnsureTouchScreenSizeUnlocked(void)
{
    if (device_screen_width <= 0 || device_screen_height <= 0)
    {
        device_screen_width = [Screen getScreenWidth];
        device_screen_height = [Screen getScreenHeight];
    }
}

static void zxMapOrientedCoordinate(double x, double y, int orientation,
                                    double screenW, double screenH,
                                    double *outX, double *outY)
{
    double px = x;
    double py = y;
    if (orientation == 3)
    {
        px = (screenW - 1.0) - y;
        py = x;
    }
    else if (orientation == 4)
    {
        px = y;
        py = (screenH - 1.0) - x;
    }
    else if (orientation == 2)
    {
        px = (screenW - 1.0) - x;
        py = (screenH - 1.0) - y;
    }
    if (px < 0.0) px = 0.0;
    if (px > screenW - 1.0) px = screenW - 1.0;
    if (py < 0.0) py = 0.0;
    if (py > screenH - 1.0) py = screenH - 1.0;
    if (outX) *outX = px;
    if (outY) *outY = py;
}

static void zxDispatchSingleTouchUnlocked(int touchType, int fingerIndex, float x, float y)
{
    zxEnsureTouchScreenSizeUnlocked();
    if (device_screen_width <= 0 || device_screen_height <= 0) return;
    if (fingerIndex < 0 || fingerIndex >= MAX_FINGER_INDEX) return;

    IOHIDEventRef parent = IOHIDEventCreateDigitizerEvent(
        kCFAllocatorDefault, mach_absolute_time(), 3, 99, 1, 0, 0,
        0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0, 0, 0);
    IOHIDEventSetIntegerValue(parent, 0xb0019, 1);
    IOHIDEventSetIntegerValue(parent, 0x4, 1);

    appendChildEvent(parent, touchType, fingerIndex, x, y);
    switch (touchType)
    {
        case TOUCH_MOVE:
            eventsToAppend[fingerIndex][EVENT_VALID_INDEX] = VALID_AT_NEXT_APPEND;
            eventsToAppend[fingerIndex][EVENT_TYPE_INDEX] = TOUCH_MOVE;
            eventsToAppend[fingerIndex][EVENT_X_INDEX] = (int)llround(x);
            eventsToAppend[fingerIndex][EVENT_Y_INDEX] = (int)llround(y);
            break;
        case TOUCH_DOWN:
            eventsToAppend[fingerIndex][EVENT_VALID_INDEX] = VALID_AT_NEXT_APPEND;
            eventsToAppend[fingerIndex][EVENT_TYPE_INDEX] = TOUCH_DOWN;
            eventsToAppend[fingerIndex][EVENT_X_INDEX] = (int)llround(x);
            eventsToAppend[fingerIndex][EVENT_Y_INDEX] = (int)llround(y);
            break;
        case TOUCH_UP:
            eventsToAppend[fingerIndex][EVENT_VALID_INDEX] = NOT_VALID;
            break;
    }

    for (int i = 0; i < MAX_FINGER_INDEX; i++)
    {
        if (eventsToAppend[i][EVENT_VALID_INDEX] == VALID)
        {
            appendChildEvent(parent, eventsToAppend[i][EVENT_TYPE_INDEX], i,
                             eventsToAppend[i][EVENT_X_INDEX], eventsToAppend[i][EVENT_Y_INDEX]);
        }
        else if (eventsToAppend[i][EVENT_VALID_INDEX] == VALID_AT_NEXT_APPEND)
        {
            eventsToAppend[i][EVENT_VALID_INDEX] = VALID;
        }
    }

    IOHIDEventSetIntegerValue(parent, 0xb0007, 0x23);
    IOHIDEventSetIntegerValue(parent, 0xb0008, 0x1);
    IOHIDEventSetIntegerValue(parent, 0xb0009, 0x1);

    zxBlackoutBeginInput();
    postIOHIDEvent(parent);
    CFRelease(parent);

    bool anyFingerActive = false;
    for (int i = 0; i < MAX_FINGER_INDEX; i++)
    {
        if (eventsToAppend[i][EVENT_VALID_INDEX] != NOT_VALID)
        {
            anyFingerActive = true;
            break;
        }
    }
    if (!anyFingerActive)
    {
        zxBlackoutEndInput();
    }
}

static void zxSleepMilliseconds(double ms)
{
    if (ms <= 0.0) return;
    uint64_t totalUs = (uint64_t)llround(ms * 1000.0);
    while (totalUs > 0)
    {
        useconds_t chunk = totalUs > 500000ULL ? 500000U : (useconds_t)totalUs;
        usleep(chunk);
        totalUs -= chunk;
    }
}

static double zxApplyJitter(double coord, int jitterPx)
{
    if (jitterPx <= 0) return coord;
    uint32_t span = (uint32_t)(jitterPx * 2 + 1);
    int delta = (int)arc4random_uniform(span) - jitterPx;
    return coord + (double)delta;
}

/*
get count from data array by socket
*/
static int getTouchCountFromDataArray(UInt8* dataArray)
{
	int count = (dataArray[0] - '0');
	return count;
}

/*
get type from data array by socket
*/
static int getTouchTypeFromDataArray(UInt8* dataArray, int index)
{
	int type = (dataArray[1+index*TOUCH_DATA_LEN] - '0');
	return type;
}

/*
get index from data array by socket
*/
static int getTouchIndexFromDataArray(UInt8* dataArray, int index)
{
	int touchIndex = 0;
	for (int i = 2; i <= 3; i++)
	{
		touchIndex += (dataArray[i+index*TOUCH_DATA_LEN] - '0')*pow(10, 3-i);
	}
	return touchIndex;
}

/*
get x from data array by socket
*/
static float getTouchXFromDataArray(UInt8* dataArray, int index)
{
	int x = 0;
	for (int i = 4; i <= 8; i++)
	{
		x += (dataArray[i+index*TOUCH_DATA_LEN] - '0')*pow(10, 8-i);
	}
	return x/10.0;
}


/*
get y from data array by socket
*/
static float getTouchYFromDataArray(UInt8* dataArray, int index)
{
	int y = 0;
	for (int i = 9; i <= 13; i++)
	{
		y += (dataArray[i+index*TOUCH_DATA_LEN] - '0')*pow(10, 13-i);
	}
	return y/10.0;
}

/*
Get the child event of touching down.
index: index of the finger
x: coordinate x of the screen (before conversion)
y: coordinate y of the screen (before conversion)
*/
static IOHIDEventRef generateChildEventTouchDown(int index, float x, float y)
{
	IOHIDEventRef child = IOHIDEventCreateDigitizerFingerEvent(kCFAllocatorDefault, mach_absolute_time(), index, 3, 3, x/device_screen_width, y/device_screen_height, 0.0f, 0.0f, 0.0f, 1, 1, 0);
    IOHIDEventSetFloatValue(child, 0xb0014, 0.04f); //set the major index getRandomNumberFloat(0.03, 0.05)
    IOHIDEventSetFloatValue(child, 0xb0015, 0.04f); //set the minor index
	return child;
}

/*
Get the child event of touching move. 
index: index of the finger
x: coordinate x of the screen (before conversion)
y: coordinate y of the screen (before conversion)
*/
static IOHIDEventRef generateChildEventTouchMove(int index, float x, float y)
{
	IOHIDEventRef child = IOHIDEventCreateDigitizerFingerEvent(kCFAllocatorDefault, mach_absolute_time(), index, 3, 4, x/device_screen_width, y/device_screen_height, 0.0f, 0.0f, 0.0f, 1, 1, 0);
    IOHIDEventSetFloatValue(child, 0xb0014, 0.04f); //set the major index
    IOHIDEventSetFloatValue(child, 0xb0015, 0.04f); //set the minor index
	return child;
}

/*
Get the child event of touching up.
index: index of the finger
x: coordinate x of the screen (before conversion)
y: coordinate y of the screen (before conversion)
*/
static IOHIDEventRef generateChildEventTouchUp(int index, float x, float y)
{
	IOHIDEventRef child = IOHIDEventCreateDigitizerFingerEvent(kCFAllocatorDefault, mach_absolute_time(), index, 3, 2, x/device_screen_width, y/device_screen_height, 0.0f, 0.0f, 0.0f, 0, 0, 0);
    IOHIDEventSetFloatValue(child, 0xb0014, 0.04f); //set the major index
    IOHIDEventSetFloatValue(child, 0xb0015, 0.04f); //set the minor index
	return child;
}

/**
Append child event to parent
*/
static void appendChildEvent(IOHIDEventRef parent, int type, int index, float x, float y)
{
    switch (type)
    {
        case TOUCH_MOVE:
			IOHIDEventAppendEvent(parent, generateChildEventTouchMove(index, x, y));
            break;
        case TOUCH_DOWN:
            IOHIDEventAppendEvent(parent, generateChildEventTouchDown(index, x, y));
            break;
        case TOUCH_UP:
            IOHIDEventAppendEvent(parent, generateChildEventTouchUp(index, x, y));
            break;
        default:
            NSLog(@"com.iossfp.springboard: Unknown touch event type in appendChildEvent, type: %d", type);
    }
}


/**
Perform touch events with data received from socket
*/
static void performTouchFromRawDataUnlocked(UInt8 *eventData)
{
    zxEnsureTouchScreenSizeUnlocked();
    if (device_screen_width <= 0 || device_screen_height <= 0) return;

    // generate a parent event
	IOHIDEventRef parent = IOHIDEventCreateDigitizerEvent(kCFAllocatorDefault, mach_absolute_time(), 3, 99, 1, 0, 0, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0, 0, 0); 
    IOHIDEventSetIntegerValue(parent , 0xb0019, 1); //set flags of parent event   flags: 0x20001 -> 0xa0001
    IOHIDEventSetIntegerValue(parent , 0x4, 1); //set flags of parent event   flags: 0xa0001 -> 0xa0011

    int count = getTouchCountFromDataArray(eventData);
    if (count < 0) count = 0;
    if (count > MAX_FINGER_INDEX) count = MAX_FINGER_INDEX;
    for (int i = 0; i < count; i++)
    {
        int touchType = getTouchTypeFromDataArray(eventData, i);
        float x = getTouchXFromDataArray(eventData, i);
        float y = getTouchYFromDataArray(eventData, i);
        int index = getTouchIndexFromDataArray(eventData, i);
        if (index < 0 || index >= MAX_FINGER_INDEX) continue;

        appendChildEvent(parent, touchType, index, x, y); // append child event to parent

        switch (touchType)
        {
            case TOUCH_MOVE:
                eventsToAppend[index][EVENT_VALID_INDEX] = VALID_AT_NEXT_APPEND;
                eventsToAppend[index][EVENT_TYPE_INDEX] = TOUCH_MOVE;
                eventsToAppend[index][EVENT_X_INDEX] = (int)x;
                eventsToAppend[index][EVENT_Y_INDEX] = (int)y;
                break;
            case TOUCH_DOWN:
                eventsToAppend[index][EVENT_VALID_INDEX] = VALID_AT_NEXT_APPEND;
                eventsToAppend[index][EVENT_TYPE_INDEX] = TOUCH_DOWN;
                eventsToAppend[index][EVENT_X_INDEX] = (int)x;
                eventsToAppend[index][EVENT_Y_INDEX] = (int)y;
                break;
            case TOUCH_UP:
                eventsToAppend[index][EVENT_VALID_INDEX] = NOT_VALID;
                break;
        }
    }

    for (int i = 0; i < MAX_FINGER_INDEX; i++)
    {
        if (eventsToAppend[i][EVENT_VALID_INDEX] == VALID)
        {
            appendChildEvent(parent, eventsToAppend[i][EVENT_TYPE_INDEX], i, eventsToAppend[i][EVENT_X_INDEX], eventsToAppend[i][EVENT_Y_INDEX]);
        }
        else if (eventsToAppend[i][EVENT_VALID_INDEX] == VALID_AT_NEXT_APPEND) // make it valid
        {
            eventsToAppend[i][EVENT_VALID_INDEX] = VALID;
        }
    }

    IOHIDEventSetIntegerValue(parent, 0xb0007, 0x23);
    IOHIDEventSetIntegerValue(parent, 0xb0008, 0x1);
    IOHIDEventSetIntegerValue(parent, 0xb0009, 0x1);

    zxBlackoutBeginInput();
    postIOHIDEvent(parent);
    CFRelease(parent);

    bool anyFingerActive = false;
    for (int i = 0; i < MAX_FINGER_INDEX; i++)
    {
        if (eventsToAppend[i][EVENT_VALID_INDEX] != NOT_VALID)
        {
            anyFingerActive = true;
            break;
        }
    }
    if (!anyFingerActive)
    {
        zxBlackoutEndInput();
    }
}

void performTouchFromRawData(UInt8 *eventData)
{
    if (!eventData) return;
    dispatch_sync(zxTouchDispatchQueue(), ^{
        performTouchFromRawDataUnlocked(eventData);
    });
}

NSDictionary *zxPerformGestureRequest(NSDictionary *request, NSString **errorOut)
{
    if (![request isKindOfClass:[NSDictionary class]])
    {
        if (errorOut) *errorOut = @"GESTURE_INVALID: request must be a JSON object";
        return nil;
    }
    NSString *action = [request[@"action"] isKindOfClass:[NSString class]] ? request[@"action"] : @"";
    BOOL isTap = [action isEqualToString:@"tap"];
    BOOL isLongPress = [action isEqualToString:@"long_press"];
    BOOL isDrag = [action isEqualToString:@"drag"];
    BOOL isSwipe = [action isEqualToString:@"swipe"];
    if (!isTap && !isLongPress && !isDrag && !isSwipe)
    {
        if (errorOut) *errorOut = @"GESTURE_INVALID: action must be tap, long_press, drag, or swipe";
        return nil;
    }

    int fingerIndex = [request[@"fingerIndex"] isKindOfClass:[NSNumber class]] ? [request[@"fingerIndex"] intValue] : 1;
    if (fingerIndex < 1 || fingerIndex >= MAX_FINGER_INDEX)
    {
        if (errorOut) *errorOut = @"GESTURE_INVALID: fingerIndex must be 1..19";
        return nil;
    }

    int jitterPx = [request[@"jitterPx"] isKindOfClass:[NSNumber class]] ? [request[@"jitterPx"] intValue] : 0;
    if (jitterPx < 0 || jitterPx > 20)
    {
        if (errorOut) *errorOut = @"GESTURE_INVALID: jitterPx must be 0..20";
        return nil;
    }

    int orientation = 1;
    id oriObj = request[@"orientation"];
    if (!oriObj || oriObj == [NSNull null] || ([oriObj isKindOfClass:[NSString class]] && [(NSString *)oriObj isEqualToString:@"auto"]))
    {
        orientation = [Screen getCachedScreenOrientation];
        if (orientation < 1 || orientation > 4) orientation = 1;
    }
    else if ([oriObj isKindOfClass:[NSString class]] && [(NSString *)oriObj isEqualToString:@"raw"])
    {
        orientation = 1;
    }
    else if ([oriObj isKindOfClass:[NSNumber class]])
    {
        orientation = [oriObj intValue];
        if (orientation < 1 || orientation > 4)
        {
            if (errorOut) *errorOut = @"GESTURE_INVALID: orientation must be auto, raw, or 1..4";
            return nil;
        }
    }
    else
    {
        if (errorOut) *errorOut = @"GESTURE_INVALID: orientation must be auto, raw, or 1..4";
        return nil;
    }

    double wpX[8] = {0}, wpY[8] = {0};
    int wpCount = 0;
    double holdBeforeMs = 0, durationMs = 0, holdAfterMs = 0;
    int steps = 12;
    BOOL easeOut = NO;

    if (isTap || isLongPress)
    {
        if (![request[@"x"] isKindOfClass:[NSNumber class]] || ![request[@"y"] isKindOfClass:[NSNumber class]])
        {
            if (errorOut) *errorOut = @"GESTURE_INVALID: tap/long_press requires numeric x and y";
            return nil;
        }
        wpX[0] = [request[@"x"] doubleValue];
        wpY[0] = [request[@"y"] doubleValue];
        if (!isfinite(wpX[0]) || !isfinite(wpY[0]))
        {
            if (errorOut) *errorOut = @"GESTURE_INVALID: x/y must be finite";
            return nil;
        }
        wpX[1] = wpX[0];
        wpY[1] = wpY[0];
        wpCount = 2;
        if (isTap)
        {
            holdBeforeMs = [request[@"holdMs"] isKindOfClass:[NSNumber class]] ? [request[@"holdMs"] doubleValue] : 50.0;
        }
        else
        {
            holdBeforeMs = [request[@"durationMs"] isKindOfClass:[NSNumber class]] ? [request[@"durationMs"] doubleValue] : 600.0;
        }
        if (!isfinite(holdBeforeMs) || holdBeforeMs < 0.0 || holdBeforeMs > 15000.0)
        {
            if (errorOut) *errorOut = @"GESTURE_INVALID: hold/duration must be 0..15000 ms";
            return nil;
        }
    }
    else
    {
        id wpObj = request[@"waypoints"];
        if (wpObj && wpObj != [NSNull null])
        {
            if (![wpObj isKindOfClass:[NSArray class]])
            {
                if (errorOut) *errorOut = @"GESTURE_INVALID: waypoints must be an array of 2..8 [x,y] pairs";
                return nil;
            }
            NSArray *wpArr = (NSArray *)wpObj;
            if (wpArr.count < 2 || wpArr.count > 8)
            {
                if (errorOut) *errorOut = @"GESTURE_INVALID: waypoints must contain 2..8 points";
                return nil;
            }
            for (NSUInteger i = 0; i < wpArr.count; i++)
            {
                id pt = wpArr[i];
                if (![pt isKindOfClass:[NSArray class]] || [(NSArray *)pt count] != 2 ||
                    ![((NSArray *)pt)[0] isKindOfClass:[NSNumber class]] ||
                    ![((NSArray *)pt)[1] isKindOfClass:[NSNumber class]])
                {
                    if (errorOut) *errorOut = @"GESTURE_INVALID: each waypoint must be numeric [x,y]";
                    return nil;
                }
                double px = [((NSArray *)pt)[0] doubleValue];
                double py = [((NSArray *)pt)[1] doubleValue];
                if (!isfinite(px) || !isfinite(py))
                {
                    if (errorOut) *errorOut = @"GESTURE_INVALID: waypoint coordinates must be finite";
                    return nil;
                }
                wpX[i] = px;
                wpY[i] = py;
            }
            wpCount = (int)wpArr.count;
        }
        else
        {
            if (![request[@"x1"] isKindOfClass:[NSNumber class]] || ![request[@"y1"] isKindOfClass:[NSNumber class]] ||
                ![request[@"x2"] isKindOfClass:[NSNumber class]] || ![request[@"y2"] isKindOfClass:[NSNumber class]])
            {
                if (errorOut) *errorOut = @"GESTURE_INVALID: drag/swipe requires numeric x1, y1, x2, y2 or waypoints";
                return nil;
            }
            wpX[0] = [request[@"x1"] doubleValue];
            wpY[0] = [request[@"y1"] doubleValue];
            wpX[1] = [request[@"x2"] doubleValue];
            wpY[1] = [request[@"y2"] doubleValue];
            if (!isfinite(wpX[0]) || !isfinite(wpY[0]) || !isfinite(wpX[1]) || !isfinite(wpY[1]))
            {
                if (errorOut) *errorOut = @"GESTURE_INVALID: coordinates must be finite";
                return nil;
            }
            wpCount = 2;
        }
        holdBeforeMs = [request[@"holdBeforeMs"] isKindOfClass:[NSNumber class]]
                       ? [request[@"holdBeforeMs"] doubleValue] : (isDrag ? 120.0 : 0.0);
        durationMs = [request[@"durationMs"] isKindOfClass:[NSNumber class]]
                     ? [request[@"durationMs"] doubleValue] : (isDrag ? 420.0 : 250.0);
        holdAfterMs = [request[@"holdAfterMs"] isKindOfClass:[NSNumber class]]
                      ? [request[@"holdAfterMs"] doubleValue] : (isDrag ? 100.0 : 0.0);
        steps = [request[@"steps"] isKindOfClass:[NSNumber class]] ? [request[@"steps"] intValue] : 12;
        if (steps < 2 || steps > 60)
        {
            if (errorOut) *errorOut = @"GESTURE_INVALID: steps must be 2..60";
            return nil;
        }
        if (!isfinite(holdBeforeMs) || !isfinite(durationMs) || !isfinite(holdAfterMs) ||
            holdBeforeMs < 0.0 || durationMs < 1.0 || holdAfterMs < 0.0 ||
            (holdBeforeMs + durationMs + holdAfterMs) > 15000.0)
        {
            if (errorOut) *errorOut = @"GESTURE_INVALID: total gesture duration must be <= 15000 ms";
            return nil;
        }
        NSString *curve = [request[@"curve"] isKindOfClass:[NSString class]] ? request[@"curve"] : @"linear";
        if ([curve isEqualToString:@"ease_out"])
        {
            easeOut = YES;
        }
        else if (![curve isEqualToString:@"linear"])
        {
            if (errorOut) *errorOut = @"GESTURE_INVALID: curve must be linear or ease_out";
            return nil;
        }
    }

    __block double physX1 = 0, physY1 = 0, physX2 = 0, physY2 = 0;
    __block double elapsedMs = 0.0;
    __block NSString *execError = nil;
    // Copy stack arrays into a small heap/struct value? Use local pointers copied into block-safe fixed struct.
    struct ZXWaypoints { double x[8]; double y[8]; int count; } pts = {};
    for (int i = 0; i < wpCount; i++) { pts.x[i] = wpX[i]; pts.y[i] = wpY[i]; }
    pts.count = wpCount;

    dispatch_sync(zxTouchDispatchQueue(), ^{
        zxEnsureTouchScreenSizeUnlocked();
        if (device_screen_width <= 0 || device_screen_height <= 0)
        {
            execError = @"GESTURE_SCREEN_UNAVAILABLE: screen size not initialized";
            return;
        }
        if (senderID == 0)
        {
            execError = @"GESTURE_SENDER_ID_MISSING: touch senderID is 0";
            return;
        }
        double physPtsX[8] = {0}, physPtsY[8] = {0};
        for (int i = 0; i < pts.count; i++)
        {
            double lx = (isTap || isLongPress) ? (i == 0 ? zxApplyJitter(pts.x[0], jitterPx) : pts.x[0]) : zxApplyJitter(pts.x[i], jitterPx);
            double ly = (isTap || isLongPress) ? (i == 0 ? zxApplyJitter(pts.y[0], jitterPx) : pts.y[0]) : zxApplyJitter(pts.y[i], jitterPx);
            if ((isTap || isLongPress) && i > 0)
            {
                physPtsX[i] = physPtsX[0];
                physPtsY[i] = physPtsY[0];
            }
            else
            {
                zxMapOrientedCoordinate(lx, ly, orientation, device_screen_width, device_screen_height, &physPtsX[i], &physPtsY[i]);
            }
        }
        physX1 = physPtsX[0];
        physY1 = physPtsY[0];
        physX2 = physPtsX[pts.count - 1];
        physY2 = physPtsY[pts.count - 1];

        double segLen[7] = {0};
        double totalLen = 0.0;
        for (int i = 0; i + 1 < pts.count; i++)
        {
            double dx = physPtsX[i + 1] - physPtsX[i];
            double dy = physPtsY[i + 1] - physPtsY[i];
            segLen[i] = hypot(dx, dy);
            totalLen += segLen[i];
        }

        CFAbsoluteTime startTime = CFAbsoluteTimeGetCurrent();
        BOOL fingerDown = NO;
        double lastX = physX1, lastY = physY1;
        @try {
            zxDispatchSingleTouchUnlocked(TOUCH_DOWN, fingerIndex, (float)physX1, (float)physY1);
            fingerDown = YES;
            if (holdBeforeMs > 0.0)
            {
                zxSleepMilliseconds(holdBeforeMs);
            }
            if (isDrag || isSwipe)
            {
                double stepMs = durationMs / (double)steps;
                for (int s = 1; s <= steps; s++)
                {
                    double t = (double)s / (double)steps;
                    if (easeOut)
                    {
                        double inv = 1.0 - t;
                        t = 1.0 - inv * inv;
                    }
                    if (totalLen <= 1e-6 || pts.count <= 2)
                    {
                        lastX = physX1 + (physX2 - physX1) * t;
                        lastY = physY1 + (physY2 - physY1) * t;
                    }
                    else
                    {
                        double targetDist = t * totalLen;
                        double acc = 0.0;
                        int seg = pts.count - 2;
                        for (int i = 0; i + 1 < pts.count; i++)
                        {
                            if (targetDist <= acc + segLen[i] || i + 2 == pts.count)
                            {
                                seg = i;
                                break;
                            }
                            acc += segLen[i];
                        }
                        double localT = segLen[seg] > 1e-6 ? ((targetDist - acc) / segLen[seg]) : 1.0;
                        if (localT < 0.0) localT = 0.0;
                        if (localT > 1.0) localT = 1.0;
                        lastX = physPtsX[seg] + (physPtsX[seg + 1] - physPtsX[seg]) * localT;
                        lastY = physPtsY[seg] + (physPtsY[seg + 1] - physPtsY[seg]) * localT;
                    }
                    zxSleepMilliseconds(stepMs);
                    zxDispatchSingleTouchUnlocked(TOUCH_MOVE, fingerIndex, (float)lastX, (float)lastY);
                }
                if (holdAfterMs > 0.0)
                {
                    zxSleepMilliseconds(holdAfterMs);
                }
            }
        } @finally {
            if (fingerDown)
            {
                zxDispatchSingleTouchUnlocked(TOUCH_UP, fingerIndex, (float)lastX, (float)lastY);
            }
        }
        elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0;
    });

    if (execError)
    {
        if (errorOut) *errorOut = execError;
        return nil;
    }
    return @{
        @"ok": @YES,
        @"action": action,
        @"orientation": @(orientation),
        @"elapsedMs": @(elapsedMs),
        @"waypointCount": @(wpCount),
        @"start": @[@((NSInteger)llround(physX1)), @((NSInteger)llround(physY1))],
        @"end": @[@((NSInteger)llround(physX2)), @((NSInteger)llround(physY2))],
    };
}

/**
Post the parent event
*/
static void postIOHIDEvent(IOHIDEventRef event)
{
    static IOHIDEventSystemClientRef ioSystemClient = NULL;
    if (!ioSystemClient){
        ioSystemClient = IOHIDEventSystemClientCreate(kCFAllocatorDefault);
    }
	if (senderID != 0)
    	IOHIDEventSetSenderID(event, senderID);
	else
	{		
		NSLog(@"### com.iossfp.springboard: sender id is 0!");
		return;
	}
    IOHIDEventSystemClientDispatchEvent(ioSystemClient, event);
}

/*
Get sender id. If the device has not been rebooted, read senderid from file. Otherwise start set sender id callback
*/
void initSenderId()
{
    NSString *plistPath = [NSString stringWithFormat:@"%@/coreutils/touching/%@", getDocumentRoot(), TOUCH_SENDER_ID_PLIST_FILE_NAME];
    if ([[NSFileManager defaultManager] fileExistsAtPath:plistPath])
    {
        // check start time
        NSInteger currentTime = [[NSDate date] timeIntervalSince1970];
        NSInteger timeSinceReboot = [NSProcessInfo processInfo].systemUptime;
        NSInteger thisRebootTime = currentTime - timeSinceReboot;
        NSLog(@"com.iossfp.springboard: currentTime: %ld, time since reboot: %ld, last reboot time: %ld", currentTime, timeSinceReboot, thisRebootTime);
        
        NSDictionary *data = [NSDictionary dictionaryWithContentsOfFile:plistPath];
        NSInteger lastRebootTime = [data[@"lastReboot"] longValue];
        
        if (abs(lastRebootTime - thisRebootTime) <= 3)
        {
            senderID = [data[@"senderID"] longLongValue];
            NSLog(@"com.iossfp.springboard: since the device has not been rebooted. Read sender id from the file. SenderID get: %qX", senderID);
            return;
        }
    }
    
    NSLog(@"com.iossfp.springboard: cannot read the sender id from file because the file doesn't exist or the device has restarted. Start set senderid callback.");
    startSetSenderIDCallBack();

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        // I know the code here is bad here, change this later.
        while (true)
        {
            [NSThread sleepForTimeInterval:2.0f];

            if (ioHIDEventSystemForSenderID != NULL && senderID != 0x0) // unregister the callback
            {
                IOHIDEventSystemClientUnregisterEventCallback(ioHIDEventSystemForSenderID);
                IOHIDEventSystemClientUnscheduleWithRunLoop(ioHIDEventSystemForSenderID, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
                NSLog(@"com.iossfp.springboard: unregister get sender id callback!");
                break;
            }
        }
    });

}


/*
Get the sender id and unregister itself.
*/
static void setSenderIdCallback(void* target, void* refcon, IOHIDServiceRef service, IOHIDEventRef event)
{
    if (IOHIDEventGetType(event) == kIOHIDEventTypeDigitizer){
		if (senderID == 0x0)
        {
            NSError *err = nil;
            [[NSFileManager defaultManager] createDirectoryAtPath:[NSString stringWithFormat:@"%@/coreutils/touching/", getDocumentRoot()] withIntermediateDirectories:YES attributes:nil error:&err];
            if (err)
            {
                NSLog(@"Cannot save senderid for future use, but the tweak should work fine. Error: %@", err);
            }

			senderID = IOHIDEventGetSenderID(event);

            NSInteger currentTime = [[NSDate date] timeIntervalSince1970];
            NSInteger timeSinceReboot = [NSProcessInfo processInfo].systemUptime;
            NSInteger rebootTime = currentTime - timeSinceReboot;

            NSDictionary *dict = @{@"lastReboot":@(rebootTime), @"senderID": @(senderID)};

            [dict writeToFile:[NSString stringWithFormat:@"%@/coreutils/touching/%@", getDocumentRoot(), TOUCH_SENDER_ID_PLIST_FILE_NAME] atomically: YES];

            NSLog(@"com.iossfp.springboard: sender id is: %qX", senderID);
        }
    }
}

/**
Start the callback for setting sender id
*/
void startSetSenderIDCallBack()
{
    ioHIDEventSystemForSenderID = IOHIDEventSystemClientCreate(kCFAllocatorDefault);
    IOHIDEventSystemClientScheduleWithRunLoop(ioHIDEventSystemForSenderID, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    IOHIDEventSystemClientRegisterEventCallback(ioHIDEventSystemForSenderID, (IOHIDEventSystemClientEventCallback)setSenderIdCallback, NULL, NULL);
}

/*!!!!!!!!! Here, all the functions here will be moved to a class instance. This function is just for temporary use.*/
void initTouchGetScreenSize()
{
    device_screen_width = [Screen getScreenWidth];
    device_screen_height = [Screen getScreenHeight];
}
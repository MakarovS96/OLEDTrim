// Test-only log of WindowServer's latest Metal submissions on Apple GPUs.
// AppUsage is optional driver telemetry. Polls can miss intervening submissions.
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <mach/mach_time.h>
#include <signal.h>
#include <stdio.h>
#include <unistd.h>

static volatile sig_atomic_t done;
static void finish(int signum) { done = 1; }

static long long number(CFDictionaryRef entry, CFStringRef key) {
    CFTypeRef value = CFDictionaryGetValue(entry, key);
    long long n = 0;
    if (value && CFGetTypeID(value) == CFNumberGetTypeID())
        CFNumberGetValue(value, kCFNumberLongLongType, &n);
    return n;
}

static int sample(io_registry_entry_t client, int index) {
    CFTypeRef usage = IORegistryEntryCreateCFProperty(client, CFSTR("AppUsage"), NULL, 0);
    if (!usage) return 0;
    long long submitted = 0, total = 0;
    if (CFGetTypeID(usage) == CFArrayGetTypeID()) {
        for (CFIndex i = 0; i < CFArrayGetCount(usage); ++i) {
            CFTypeRef row = CFArrayGetValueAtIndex(usage, i);
            if (CFGetTypeID(row) != CFDictionaryGetTypeID()) continue;
            CFTypeRef api = CFDictionaryGetValue(row, CFSTR("API"));
            if (!api || !CFEqual(api, CFSTR("Metal"))) continue;
            long long t = number(row, CFSTR("lastSubmittedTime"));
            if (t > submitted) submitted = t;
            total += number(row, CFSTR("accumulatedGPUTime"));
        }
    }
    CFRelease(usage);
    if (!submitted) return 0;
    printf("%llu,%d,%lld,%lld\n", clock_gettime_nsec_np(CLOCK_UPTIME_RAW), index, submitted, total);
    return 1;
}

int main(void) {
    io_service_t accelerator = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"));
    io_iterator_t children;
    if (!accelerator || IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &children) != KERN_SUCCESS)
        return 2;
    io_registry_entry_t clients[16], client;
    int count = 0;
    signal(SIGTERM, finish);
    signal(SIGINT, finish);
    puts("poll_ns,client,last_submit_ns,accumulated_gpu_ns");
    while ((client = IOIteratorNext(children))) {
        CFTypeRef owner = IORegistryEntryCreateCFProperty(client, CFSTR("IOUserClientCreator"), NULL, 0);
        if (owner && CFGetTypeID(owner) == CFStringGetTypeID() &&
            CFStringHasSuffix(owner, CFSTR(", WindowServer")) && count < 16 && sample(client, count)) {
            clients[count++] = client;
        } else {
            IOObjectRelease(client);
        }
        if (owner) CFRelease(owner);
    }
    IOObjectRelease(children);
    IOObjectRelease(accelerator);
    if (!count) return 3;
    while (!done) {
        usleep(2000);
        for (int i = 0; i < count; ++i) sample(clients[i], i);
    }
    for (int i = 0; i < count; ++i) IOObjectRelease(clients[i]);
    return 0;
}

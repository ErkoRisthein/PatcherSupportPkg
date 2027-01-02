// Argument buffers on Ivy Bridge: what IvyBridgeArgumentEncoder.m and IvyBridgeArgumentBindings.m share.
#import "LegacyMetalCompat.h"
#pragma clang diagnostic ignored "-Wdeprecated-declarations"  // MTLArgument: the drivers' reflection is macOS 12's

enum { kABConstant, kABPointer, kABTexture, kABSampler };
typedef struct { uint32_t id, offset, kind; } ABSlot;  // a member: [[id]], byte offset, kAB*

// The C layout of an argument buffer's struct (the offsets its shaders read), as ABSlots; ids of nested members count from
// their parent's.
void abFlatten(MTLStructType *type, NSUInteger idBase, NSMutableData *slots, NSUInteger *size, NSUInteger *align);
// The struct of the argument buffer that the pointer with this id leads to, nil if it leads to something else.
MTLStructType *abInnerArgumentBuffer(MTLStructType *type, NSUInteger memberId);
// What a token (id << 32 | offset) in an argument buffer names, nil if it is gone.
id abResourceForToken(uint64_t token);
void installIvyBridgeArgumentEncoders(Class device);

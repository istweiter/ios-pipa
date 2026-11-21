/*
 * One-shot Metal.framework discovery probe for ios-pipa.
 *
 * Launched from configd to check device discovery, offscreen rendering and
 * coherence of caller-owned memory imported through Metal.framework.
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <fcntl.h>
#ifdef PIPA_MTL2PROBE_AIR
#import <IOSurface/IOSurfaceRef.h>
#include <dlfcn.h>
#include <spawn.h>
#include <sys/wait.h>
#endif
#include <stdio.h>
#include <stdlib.h>
#include <signal.h>
#include <stdint.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <string.h>
#include <unistd.h>

#define LOG_LIMIT (64 * 1024)
#define RENDER_SIDE 64

static void
gpu_timeout(int signo)
{
	(void)signo;
	static const char message[] = "PIPA_MTL2PROBE_GPU_TIMEOUT after 30 seconds\n";
	(void)write(STDOUT_FILENO, message, sizeof(message) - 1);
	_exit(124);
}

static void
complete_commands(id<MTLCommandBuffer> commands)
{
	/* Keep a broken GPU wait from wedging the system's diagnostic runner. */
	struct sigaction action = {0};
	action.sa_handler = gpu_timeout;
	sigemptyset(&action.sa_mask);
	(void)sigaction(SIGALRM, &action, NULL);
	alarm(30);
	[commands commit];
	[commands waitUntilCompleted];
	alarm(0);
}

/* Exercise the actual Metal frontend and verify pixels returned by the GPU. */
static int
render_clear_readback(id<MTLDevice> device, BOOL deferred_store)
{
	const NSUInteger row_bytes = RENDER_SIDE * 4;
	const NSUInteger byte_count = row_bytes * RENDER_SIDE;
	NSUInteger bad_pixels = 0;
	NSUInteger first_bad = NSNotFound;

	printf("PIPA_MTL2PROBE_RENDER_BEGIN side=%d format=BGRA8 blue-clear deferred_store=%d\n", RENDER_SIDE, deferred_store);
	fflush(stdout);

	id<MTLCommandQueue> queue = [device newCommandQueue];
	MTLTextureDescriptor *texture_desc = [MTLTextureDescriptor
	    texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
	    width:RENDER_SIDE height:RENDER_SIDE mipmapped:NO];
	texture_desc.usage = MTLTextureUsageRenderTarget;
	texture_desc.storageMode = MTLStorageModePrivate;
	id<MTLTexture> target = queue ? [device newTextureWithDescriptor:texture_desc] : nil;
	id<MTLBuffer> readback = [device newBufferWithLength:byte_count
	    options:MTLResourceStorageModeShared];
	if (!queue || !target || !readback || ![readback contents]) {
		printf("PIPA_MTL2PROBE_RENDER_SETUP_FAILED queue=%d texture=%d readback=%d\n",
		    queue != nil, target != nil, readback != nil);
		return 1;
	}

	memset([readback contents], 0, byte_count);
	id<MTLCommandBuffer> commands = [queue commandBuffer];
	if (!commands) {
		printf("PIPA_MTL2PROBE_RENDER_SETUP_FAILED commandBuffer=nil\n");
		return 1;
	}

	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	pass.colorAttachments[0].texture = target;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = deferred_store ? MTLStoreActionUnknown : MTLStoreActionStore;
	pass.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 1.0, 1.0);
	id<MTLRenderCommandEncoder> render = [commands renderCommandEncoderWithDescriptor:pass];
	if (!render) {
		printf("PIPA_MTL2PROBE_RENDER_SETUP_FAILED renderEncoder=nil\n");
		return 1;
	}
	if (deferred_store) {
		[render memoryBarrierWithScope:MTLBarrierScopeBuffers
		    afterStages:MTLRenderStageVertex beforeStages:MTLRenderStageFragment];
		[render setColorStoreAction:MTLStoreActionStore atIndex:0];
	}
	[render endEncoding];

	id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
	if (!blit) {
		printf("PIPA_MTL2PROBE_RENDER_SETUP_FAILED blitEncoder=nil\n");
		return 1;
	}
	[blit copyFromTexture:target
	    sourceSlice:0 sourceLevel:0
	    sourceOrigin:MTLOriginMake(0, 0, 0)
	    sourceSize:MTLSizeMake(RENDER_SIDE, RENDER_SIDE, 1)
	    toBuffer:readback destinationOffset:0
	    destinationBytesPerRow:row_bytes destinationBytesPerImage:byte_count];
	[blit endEncoding];

	complete_commands(commands);

	if ([commands status] != MTLCommandBufferStatusCompleted) {
		printf("PIPA_MTL2PROBE_RENDER_COMMAND_FAILED status=%lu error=%s\n",
		    (unsigned long)[commands status], commands.error.description.UTF8String ?: "none");
		return 1;
	}

	const uint8_t *pixels = [readback contents];
	for (NSUInteger y = 0; y < RENDER_SIDE; ++y) {
		for (NSUInteger x = 0; x < RENDER_SIDE; ++x) {
			const uint8_t *pixel = pixels + y * row_bytes + x * 4;
			/* BGRA8 bytes for a solid blue clear. */
			if (pixel[0] != 0xff || pixel[1] != 0 || pixel[2] != 0 || pixel[3] != 0xff) {
				if (first_bad == NSNotFound)
					first_bad = y * RENDER_SIDE + x;
				++bad_pixels;
			}
		}
	}
	if (bad_pixels) {
		const uint8_t *pixel = pixels + first_bad * 4;
		printf("PIPA_MTL2PROBE_RENDER_FAIL bad_pixels=%lu/%u first=%lu bgra_bytes=%02x,%02x,%02x,%02x\n",
		    (unsigned long)bad_pixels, RENDER_SIDE * RENDER_SIDE, (unsigned long)first_bad,
		    pixel[0], pixel[1], pixel[2], pixel[3]);
		return 1;
	}
	printf("PIPA_MTL2PROBE_RENDER_PASS pixels=%u first=ff,00,00,ff deferred_store=%d\n", RENDER_SIDE * RENDER_SIDE, deferred_store);
	return 0;
}

/* A CPU-to-GPU-to-CPU round trip through the public no-copy API. */
static int
check_no_copy(id<MTLDevice> device)
{
	const NSUInteger pitch = RENDER_SIDE * 8;
	const NSUInteger page = (NSUInteger)getpagesize();
	const NSUInteger length = (pitch * RENDER_SIDE + page - 1) & ~(page - 1);
	void *source = mmap(NULL, length, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
	void *target = mmap(NULL, length, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
	void (^release_pages)(void *, NSUInteger) = ^(void *bytes, NSUInteger size) {
		munmap(bytes, size);
	};
	__attribute__((objc_precise_lifetime)) id<MTLBuffer> input = source == MAP_FAILED ? nil : [device newBufferWithBytesNoCopy:source
	    length:length options:MTLResourceStorageModeShared deallocator:release_pages];
	__attribute__((objc_precise_lifetime)) id<MTLBuffer> output = target == MAP_FAILED ? nil : [device newBufferWithBytesNoCopy:target
	    length:length options:MTLResourceStorageModeShared deallocator:release_pages];
	if (!input && source != MAP_FAILED)
		munmap(source, length);
	if (!output && target != MAP_FAILED)
		munmap(target, length);
	id<MTLCommandQueue> queue = [device newCommandQueue];
	if (!input || !output || !queue) {
		printf("PIPA_MTL2PROBE_NOCOPY setup input=%d output=%d queue=%d\n",
		    input != nil, output != nil, queue != nil);
		return 1;
	}

	uint8_t *source_bytes = input.contents;
	uint8_t *target_bytes = output.contents;
	if (!source_bytes || !target_bytes || source_bytes != source || target_bytes != target) {
		printf("PIPA_MTL2PROBE_NOCOPY imported pointer mismatch\n");
		return 1;
	}
	for (NSUInteger i = 0; i < length; i++)
		source_bytes[i] = (uint8_t)(0x5a ^ (i * 13 + i / 64));
	memset(target_bytes, 0xa5, length);

	id<MTLCommandBuffer> commands = [queue commandBuffer];
	id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
	if (!blit) {
		printf("PIPA_MTL2PROBE_NOCOPY no blit encoder\n");
		return 1;
	}
	[blit copyFromBuffer:input sourceOffset:0 toBuffer:output destinationOffset:0 size:length];
	[blit endEncoding];
	complete_commands(commands);
	if (commands.status != MTLCommandBufferStatusCompleted) {
		printf("PIPA_MTL2PROBE_NOCOPY blit failed: %s\n", commands.error.description.UTF8String ?: "none");
		return 1;
	}
	NSUInteger bad_bytes = 0;
	for (NSUInteger i = 0; i < length; i++)
		bad_bytes += source_bytes[i] != target_bytes[i];
	printf("PIPA_MTL2PROBE_NOCOPY blit %s bad=%lu/%lu\n", bad_bytes ? "FAIL" : "PASS",
	    (unsigned long)bad_bytes, (unsigned long)length);

	MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
	    width:RENDER_SIDE height:RENDER_SIDE mipmapped:NO];
	desc.usage = MTLTextureUsageRenderTarget;
	desc.storageMode = MTLStorageModeShared;
	id<MTLTexture> texture = [output newTextureWithDescriptor:desc offset:0 bytesPerRow:pitch];
	if (!texture) {
		printf("PIPA_MTL2PROBE_NOCOPY no padded texture\n");
		return 1;
	}
	MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
	pass.colorAttachments[0].texture = texture;
	pass.colorAttachments[0].loadAction = MTLLoadActionClear;
	pass.colorAttachments[0].storeAction = MTLStoreActionStore;
	pass.colorAttachments[0].clearColor = MTLClearColorMake(1.0, 0.0, 0.0, 1.0);
	commands = [queue commandBuffer];
	id<MTLRenderCommandEncoder> render = [commands renderCommandEncoderWithDescriptor:pass];
	if (!render) {
		printf("PIPA_MTL2PROBE_NOCOPY no render encoder\n");
		return 1;
	}
	[render endEncoding];
	complete_commands(commands);
	if (commands.status != MTLCommandBufferStatusCompleted) {
		printf("PIPA_MTL2PROBE_NOCOPY clear failed: %s\n", commands.error.description.UTF8String ?: "none");
		return 1;
	}
	NSUInteger bad_pixels = 0;
	for (NSUInteger y = 0; y < RENDER_SIDE; y++) {
		for (NSUInteger x = 0; x < RENDER_SIDE; x++) {
			const uint8_t *pixel = target_bytes + y * pitch + x * 4;
			bad_pixels += pixel[0] != 0 || pixel[1] != 0 || pixel[2] != 0xff || pixel[3] != 0xff;
		}
	}
	printf("PIPA_MTL2PROBE_NOCOPY padded-clear %s bad=%lu/%u\n",
	    bad_pixels ? "FAIL" : "PASS", (unsigned long)bad_pixels, RENDER_SIDE * RENDER_SIDE);
	return bad_bytes || bad_pixels;
}

#ifdef PIPA_MTL2PROBE_AIR
static id<MTLComputePipelineState>
make_invert_pipeline(id<MTLDevice> device)
{
	void *bundle = dlopen("/System/Library/Extensions/SweetMetal2.bundle/HotMetal2", RTLD_LAZY | RTLD_LOCAL);
	id<MTLLibrary> (*library_with_air)(const void *, size_t) = bundle ?
	    dlsym(bundle, "native_bridge_metal_library_with_air") : NULL;
	id<MTLLibrary> library = library_with_air ?
	    library_with_air(pipa_mtl2probe_air, sizeof(pipa_mtl2probe_air)) : nil;
	if (bundle)
		dlclose(bundle);
	id<MTLFunction> function = [library newFunctionWithName:@"invert_texels"];
	NSError *error = nil;
	id<MTLComputePipelineState> state = function ?
	    [device newComputePipelineStateWithFunction:function error:&error] : nil;
	if (!state)
		printf("PIPA_MTL2PROBE_SHADER setup failed: %s\n", error.description.UTF8String ?: "fixture missing");
	return state;
}

/* Sample a nonidentity view and verify the actual GPU output. */
static int
check_swizzled_view(id<MTLDevice> device, id<MTLComputePipelineState> state)
{
	if (!state)
		return 1;
	const NSUInteger row = RENDER_SIDE * 4;
	uint8_t pixels[RENDER_SIDE * RENDER_SIDE * 4];
	MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
	    width:RENDER_SIDE height:RENDER_SIDE mipmapped:NO];
	desc.storageMode = MTLStorageModeShared;
	desc.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
	id<MTLTexture> input = [device newTextureWithDescriptor:desc];
	desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
	id<MTLTexture> intermediate = [device newTextureWithDescriptor:desc];
	id<MTLTexture> output = [device newTextureWithDescriptor:desc];
	const MTLTextureSwizzleChannels channels = MTLTextureSwizzleChannelsMake(
	    MTLTextureSwizzleBlue, MTLTextureSwizzleOne, MTLTextureSwizzleRed, MTLTextureSwizzleGreen);
	id<MTLTexture> view = [input newTextureViewWithPixelFormat:input.pixelFormat textureType:MTLTextureType2D
	    levels:NSMakeRange(0, 1) slices:NSMakeRange(0, 1) swizzle:channels];
	const MTLTextureSwizzleChannels actual = view.swizzle;
	id<MTLCommandQueue> queue = [device newCommandQueue];
	id<MTLCommandBuffer> commands = [queue commandBuffer];
	id<MTLComputeCommandEncoder> compute = [commands computeCommandEncoder];
	if (!view || !intermediate || !output || !compute || memcmp(&actual, &channels, sizeof channels) != 0) {
		printf("PIPA_MTL2PROBE_SWIZZLE texture/view setup failed\n");
		return 1;
	}
	const MTLRegion region = MTLRegionMake2D(0, 0, RENDER_SIDE, RENDER_SIDE);
	for (size_t i = 0; i < sizeof(pixels); i += 4) {
		pixels[i] = 0x20;
		pixels[i + 1] = 0x40;
		pixels[i + 2] = 0x80;
		pixels[i + 3] = 0xff;
	}
	[input replaceRegion:region mipmapLevel:0 withBytes:pixels bytesPerRow:row];
	[compute setComputePipelineState:state];
	[compute setTexture:view atIndex:0];
	[compute setTexture:intermediate atIndex:1];
	const MTLSize grid = MTLSizeMake(RENDER_SIDE, RENDER_SIDE, 1);
	const MTLSize group = MTLSizeMake(8, 8, 1);
	[compute dispatchThreads:grid threadsPerThreadgroup:group];
	const id<MTLResource> resources[] = {intermediate};
	[compute memoryBarrierWithResources:resources count:1];
	[compute setTexture:intermediate atIndex:0];
	[compute setTexture:output atIndex:1];
	[compute dispatchThreads:grid threadsPerThreadgroup:group];
	[compute endEncoding];
	complete_commands(commands);
	if (commands.status != MTLCommandBufferStatusCompleted) {
		printf("PIPA_MTL2PROBE_SWIZZLE compute failed: %s\n", commands.error.description.UTF8String ?: "none");
		return 1;
	}
	memset(pixels, 0, sizeof(pixels));
	[output getBytes:pixels bytesPerRow:row fromRegion:region mipmapLevel:0];
	const uint8_t expected[4] = {0x80, 0xff, 0x20, 0x40};
	NSUInteger bad = 0;
	for (size_t i = 0; i < sizeof(pixels); i += 4)
		bad += memcmp(pixels + i, expected, sizeof(expected)) != 0;
	printf("PIPA_MTL2PROBE_SWIZZLE %s bad=%lu/%u rgba=%02x,%02x,%02x,%02x\n", bad ? "FAIL" : "PASS",
	    (unsigned long)bad, RENDER_SIDE * RENDER_SIDE, pixels[0], pixels[1], pixels[2], pixels[3]);
	return bad != 0;
}

static int
check_fresh_private_texture(id<MTLDevice> device, id<MTLComputePipelineState> state)
{
	MTLTextureDescriptor *desc = [MTLTextureDescriptor
	    texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
	                                width:RENDER_SIDE height:RENDER_SIDE mipmapped:NO];
	desc.storageMode = MTLStorageModePrivate;
	desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
	desc.allowGPUOptimizedContents = YES;
	id<MTLTexture> source = [device newTextureWithDescriptor:desc];
	desc.storageMode = MTLStorageModeShared;
	desc.usage = MTLTextureUsageShaderWrite;
	id<MTLTexture> output = [device newTextureWithDescriptor:desc];
	id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
	id<MTLComputeCommandEncoder> compute = [commands computeCommandEncoder];
	if (!state || !source || !output || !compute) {
		puts("PIPA_FRESH_PRIVATE setup failed");
		return 1;
	}
	[compute setComputePipelineState:state];
	[compute setTexture:source atIndex:0];
	[compute setTexture:output atIndex:1];
	[compute dispatchThreads:MTLSizeMake(RENDER_SIDE, RENDER_SIDE, 1)
	    threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[compute endEncoding];
	complete_commands(commands);
	if (commands.status != MTLCommandBufferStatusCompleted) {
		puts("PIPA_FRESH_PRIVATE compute failed");
		return 1;
	}

	uint8_t pixels[RENDER_SIDE * RENDER_SIDE * 4] = {0};
	[output getBytes:pixels bytesPerRow:RENDER_SIDE * 4
	     fromRegion:MTLRegionMake2D(0, 0, RENDER_SIDE, RENDER_SIDE) mipmapLevel:0];
	const uint8_t expected[4] = {255, 255, 255, 0};
	NSUInteger bad = 0;
	for (size_t i = 0; i < sizeof(pixels); i += 4)
		bad += memcmp(pixels + i, expected, sizeof(expected)) != 0;
	printf("PIPA_FRESH_PRIVATE %s bad=%lu/%u rgba=%02x,%02x,%02x,%02x\n",
	    bad ? "FAIL" : "PASS", (unsigned long)bad, RENDER_SIDE * RENDER_SIDE,
	    pixels[0], pixels[1], pixels[2], pixels[3]);
	return bad != 0;
}

@protocol PipaCompressedTextureDevice <NSObject>
- (id<MTLTexture>)newTextureWithBytesNoCopy:(void *)bytes length:(NSUInteger)length
    descriptor:(MTLTextureDescriptor *)descriptor deallocator:(void (^)(void *, NSUInteger))deallocator;
@end

/* LDR ASTC void-extent blocks. Each block is an opaque primary color. */
static unsigned
astc_channel(NSUInteger block_x, NSUInteger block_y, unsigned phase)
{
	return (unsigned)((block_x * 2 + block_y + phase) % 3);
}

static void
fill_astc_blocks(uint8_t *bytes, unsigned phase)
{
	const NSUInteger blocks = RENDER_SIDE / 4;
	const uint8_t header[8] = {0xfc, 0xfd, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff};
	for (NSUInteger y = 0; y < blocks; ++y) {
		for (NSUInteger x = 0; x < blocks; ++x) {
			uint8_t *block = bytes + (y * blocks + x) * 16;
			memcpy(block, header, sizeof(header));
			memset(block + 8, 0, 6);
			memset(block + 8 + 2 * astc_channel(x, y, phase), 0xff, 2);
			memset(block + 14, 0xff, 2);
		}
	}
}

static int
check_compressed_no_copy(id<MTLDevice> device, id<MTLComputePipelineState> state, BOOL foreign)
{
	const NSUInteger page = (NSUInteger)getpagesize();
	const NSUInteger block_bytes = (RENDER_SIDE / 4) * (RENDER_SIDE / 4) * 16;
	const NSUInteger length = (block_bytes + page - 1) & ~(page - 1);
	const NSUInteger row = RENDER_SIDE * 4;
	SEL wrap = @selector(newTextureWithBytesNoCopy:length:descriptor:deallocator:);
	if (!state || ![device respondsToSelector:wrap]) {
		printf("PIPA_COMPRESSED_NOCOPY shader or texture SPI missing\n");
		return 1;
	}
	uint8_t *bytes = mmap(NULL, length, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
	if (bytes == MAP_FAILED) {
		printf("PIPA_COMPRESSED_NOCOPY mmap failed\n");
		return 1;
	}
	fill_astc_blocks(bytes, 0);
	MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatASTC_4x4_LDR
	    width:RENDER_SIDE height:RENDER_SIDE mipmapped:NO];
	desc.storageMode = MTLStorageModeShared;
	desc.usage = MTLTextureUsageShaderRead;
	id<PipaCompressedTextureDevice> raw_device = (id<PipaCompressedTextureDevice>)device;
	void (^deallocator)(void *, NSUInteger) = nil;
	if (!foreign)
		deallocator = ^(void *address, NSUInteger size) { munmap(address, size); };
	id<MTLTexture> source = [raw_device newTextureWithBytesNoCopy:bytes length:foreign ? 0 : length
	    descriptor:desc deallocator:deallocator];
	if (!source) {
		munmap(bytes, length);
		printf("PIPA_COMPRESSED_NOCOPY ASTC import failed foreign=%d\n", foreign);
		return 1;
	}
	if (foreign && munmap(bytes, length) != 0) {
		puts("PIPA_COMPRESSED_NOCOPY foreign munmap failed");
		return 1;
	}
	desc.pixelFormat = MTLPixelFormatRGBA8Unorm;
	desc.usage = MTLTextureUsageShaderWrite;
	id<MTLTexture> output = [device newTextureWithDescriptor:desc];
	id<MTLCommandQueue> queue = [device newCommandQueue];
	const MTLSize grid = MTLSizeMake(RENDER_SIDE, RENDER_SIDE, 1);
	const MTLSize group = MTLSizeMake(8, 8, 1);
	const MTLRegion region = MTLRegionMake2D(0, 0, RENDER_SIDE, RENDER_SIDE);
	uint8_t result[RENDER_SIDE * RENDER_SIDE * 4];
	NSUInteger bad_total = 0;
	for (unsigned phase = 0; phase < (foreign ? 1u : 3u); ++phase) {
		id<MTLCommandBuffer> commands = [queue commandBuffer];
		id<MTLComputeCommandEncoder> compute = [commands computeCommandEncoder];
		if (!output || !compute) {
			printf("PIPA_COMPRESSED_NOCOPY output or encoder missing\n");
			return 1;
		}
		[compute setComputePipelineState:state];
		[compute setTexture:source atIndex:0];
		[compute setTexture:output atIndex:1];
		[compute dispatchThreads:grid threadsPerThreadgroup:group];
		[compute endEncoding];
		/* Supply new blocks after encoding. The current command must read the new phase. */
		if (!foreign)
			fill_astc_blocks(bytes, phase);
		complete_commands(commands);
		if (commands.status != MTLCommandBufferStatusCompleted) {
			printf("PIPA_COMPRESSED_NOCOPY phase=%u command failed: %s\n",
			    phase, commands.error.description.UTF8String ?: "none");
			return 1;
		}
		memset(result, 0, sizeof(result));
		[output getBytes:result bytesPerRow:row fromRegion:region mipmapLevel:0];
		NSUInteger bad = 0;
		for (NSUInteger y = 0; y < RENDER_SIDE; ++y) {
			for (NSUInteger x = 0; x < RENDER_SIDE; ++x) {
				uint8_t expected[4] = {255, 255, 255, 255};
				expected[astc_channel(x / 4, y / 4, phase)] = 0;
				bad += memcmp(result + y * row + x * 4, expected, sizeof(expected)) != 0;
			}
		}
		printf("PIPA_COMPRESSED_NOCOPY foreign=%d phase=%u %s bad=%lu/%u rgba=%02x,%02x,%02x,%02x\n",
		    foreign, phase, bad ? "FAIL" : "PASS", (unsigned long)bad, RENDER_SIDE * RENDER_SIDE,
		    result[0], result[1], result[2], result[3]);
		bad_total += bad;
	}
	return bad_total != 0;
}
static uint8_t
atlas_value(NSUInteger x, NSUInteger y, unsigned revision)
{
	return (uint8_t)(x * 17 + y * 29 + revision * 61);
}

/* Keep the IOSurface-backed view while the CPU changes its pixels between dispatches. */
static BOOL
check_glyph_atlas(id<MTLDevice> device, id<MTLComputePipelineState> state,
    const char *policy, BOOL scalar, NSUInteger requested_pitch)
{
	const NSUInteger width = scalar ? 131 : (requested_pitch == 160 ? 37 : 61);
	const NSUInteger height = 48;
	void *bundle = dlopen("/System/Library/Extensions/SweetMetal2.bundle/HotMetal2", RTLD_LAZY | RTLD_NOLOAD);
	bool (*surface_stats)(uint64_t *) = bundle ? dlsym(bundle, "native_bridge_metal_surface_stats") : NULL;
	uint64_t before[4] = {0}, after[4] = {0};
	const BOOL have_stats = surface_stats && surface_stats(before);
	if (bundle)
		dlclose(bundle);
	const NSUInteger bytes_per_pixel = scalar ? 1 : 4;
	const uint32_t fourcc = scalar ? UINT32_C(0x4c303038) : UINT32_C(0x42475241); /* L008 or BGRA */
	NSDictionary *properties = @{
		(__bridge NSString *)kIOSurfaceWidth: @(width),
		(__bridge NSString *)kIOSurfaceHeight: @(height),
		(__bridge NSString *)kIOSurfaceBytesPerElement: @(bytes_per_pixel),
		(__bridge NSString *)kIOSurfaceBytesPerRow: @(requested_pitch),
		(__bridge NSString *)kIOSurfacePixelFormat: @(fourcc),
	};
	IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)properties);
	if (!surface) {
		printf("PIPA_PADDED_READ %s %s IOSurfaceCreate failed\n", policy, scalar ? "R8" : "BGRA8");
		return NO;
	}
	const MTLPixelFormat format = scalar ? MTLPixelFormatR8Unorm : MTLPixelFormatBGRA8Unorm;
	MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
	    width:width height:height mipmapped:NO];
	desc.storageMode = MTLStorageModeShared;
	desc.usage = MTLTextureUsageShaderRead;
	id<MTLTexture> source = [device newTextureWithDescriptor:desc iosurface:surface plane:0];
	desc.pixelFormat = MTLPixelFormatRGBA8Unorm;
	desc.usage = MTLTextureUsageShaderWrite;
	id<MTLTexture> output = [device newTextureWithDescriptor:desc];
	id<MTLCommandQueue> queue = [device newCommandQueue];
	const NSUInteger pitch = IOSurfaceGetBytesPerRow(surface);
	const NSUInteger size = IOSurfaceGetAllocSize(surface);
	const char *name = scalar ? "R8" : "BGRA8";
	BOOL passed = source && output && queue && pitch == requested_pitch && pitch > width * bytes_per_pixel &&
	    size && pitch <= size / height;
	if (!passed)
		printf("PIPA_PADDED_READ %s %s setup failed src=%d dst=%d pitch=%lu\n",
		    policy, name, source != nil, output != nil, (unsigned long)pitch);
	for (unsigned rev = 0; passed && rev < 2; ++rev) {
		kern_return_t lock = IOSurfaceLock(surface, 0, NULL);
		uint8_t *base = lock == KERN_SUCCESS ? IOSurfaceGetBaseAddress(surface) : NULL;
		if (base) {
			for (NSUInteger y = 0; y < height; ++y) {
				memset(base + y * pitch, 0xde, pitch);
				for (NSUInteger x = 0; x < width; ++x) {
					uint8_t *pixel = base + y * pitch + x * bytes_per_pixel;
					const uint8_t value = atlas_value(x, y, rev);
					pixel[0] = scalar ? value : value ^ 0x9a;
					if (!scalar) {
						pixel[1] = value ^ 0x35;
						pixel[2] = value;
						pixel[3] = 0xff;
					}
				}
			}
		}
		if (lock == KERN_SUCCESS && IOSurfaceUnlock(surface, 0, NULL) != KERN_SUCCESS)
			base = NULL;
		id<MTLCommandBuffer> commands = [queue commandBuffer];
		id<MTLComputeCommandEncoder> compute = [commands computeCommandEncoder];
		if (!base || !compute) {
			printf("PIPA_PADDED_READ %s %s lock/encoder failed lock=%d\n", policy, name, lock);
			passed = NO;
			break;
		}
		[compute setComputePipelineState:state];
		[compute setTexture:source atIndex:0];
		[compute setTexture:output atIndex:1];
		[compute dispatchThreads:MTLSizeMake(width, height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
		[compute endEncoding];
		complete_commands(commands);
		if (commands.status != MTLCommandBufferStatusCompleted) {
			printf("PIPA_PADDED_READ %s %s command failed: %s\n",
			    policy, name, commands.error.description.UTF8String ?: "none");
			passed = NO;
			break;
		}
		NSMutableData *result = [NSMutableData dataWithLength:height * width * 4];
		[output getBytes:result.mutableBytes bytesPerRow:width * 4
		    fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
		const uint8_t *actual = result.bytes;
		NSUInteger bad = 0;
		for (NSUInteger y = 0; y < height; ++y) {
			for (NSUInteger x = 0; x < width; ++x) {
				const uint8_t value = atlas_value(x, y, rev);
				const uint8_t expected[4] = {255 - value,
				    scalar ? 255 : 255 - (value ^ 0x35),
				    scalar ? 255 : 255 - (value ^ 0x9a), 255};
				bad += memcmp(actual + (y * width + x) * 4, expected, sizeof(expected)) != 0;
			}
		}
		printf("PIPA_PADDED_READ %s %s rev=%u pitch=%lu %s bad=%lu/%lu\n", policy, name, rev,
		    (unsigned long)pitch, bad ? "FAIL" : "PASS", (unsigned long)bad,
		    (unsigned long)(width * height));
		passed = bad == 0;
	}
	if (have_stats && surface_stats(after))
		printf("PIPA_PADDED_PATH %s %s pitch=%lu imported=%llu refused=%llu shadow=%llu copies=%llu\n",
		    policy, name, (unsigned long)pitch, (unsigned long long)(after[0] - before[0]),
		    (unsigned long long)(after[1] - before[1]), (unsigned long long)(after[2] - before[2]),
		    (unsigned long long)(after[3] - before[3]));
	else
		printf("PIPA_PADDED_PATH %s counters unavailable\n", policy);
	CFRelease(surface);
	return passed;
}

static int
check_padded_reads(id<MTLDevice> device, id<MTLComputePipelineState> state, const char *policy)
{
	if (!state)
		return 1;
	BOOL scalar = check_glyph_atlas(device, state, policy, YES, 160);
	BOOL color = check_glyph_atlas(device, state, policy, NO, 160);
	BOOL aligned = check_glyph_atlas(device, state, policy, NO, 256);
	return !scalar || !color || !aligned;
}

static void
compare_alias_reads(void)
{
	char path[] = "/usr/local/bin/pipa-mtl2probe";
	char *args[] = {path, "--padded-reads-alias", NULL};
	char *env[] = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin", NULL};
	pid_t pid;
	fflush(stdout);
	int error = posix_spawn(&pid, path, NULL, NULL, args, env);
	if (error != 0) {
		printf("PIPA_PADDED_READ alias spawn error=%d\n", error);
		return;
	}
	int status;
	if (waitpid(pid, &status, 0) == pid)
		printf("PIPA_PADDED_READ alias child status=%#x\n", status);
}

#endif

static void
dump_file(const char *path)
{
	struct stat st;
	char buf[512];
	int fd = open(path, O_RDONLY);

	if (fd < 0) {
		printf("PIPA_MTL2PROBE_FILE_OPEN_FAILED %s\n", path);
		return;
	}
	off_t start = 0;
	if (fstat(fd, &st) == 0 && st.st_size > LOG_LIMIT) {
		start = st.st_size - LOG_LIMIT;
		if (lseek(fd, start, SEEK_SET) >= 0)
			printf("PIPA_MTL2PROBE_TRUNCATED %s offset=%lld\n", path, (long long)start);
	}
	printf("PIPA_MTL2PROBE_FILE_BEGIN %s\n", path);
	ssize_t n;
	while ((n = read(fd, buf, sizeof(buf))) > 0)
		(void)fwrite(buf, 1, (size_t)n, stdout);
	printf("\nPIPA_MTL2PROBE_FILE_END %s\n", path);
	close(fd);
}

int
main(int argc, char **argv)
{
#ifdef PIPA_MTL2PROBE_AIR
	const BOOL alias_only = argc == 2 && strcmp(argv[1], "--padded-reads-alias") == 0;
	if (alias_only)
		setenv("SWEET_M2V_SHADOW_PADDED_READS", "0", 1);
#else
	(void)argc;
#endif
	int result = 0;

	@autoreleasepool {
		const char *program = getprogname();
		printf("PIPA_MTL2PROBE_BEGIN pid=%d argv0=%s progname=%s\n", getpid(),
		    argv[0] ? argv[0] : "?", program ? program : "?");
		fflush(stdout);

		id<MTLDevice> device = MTLCreateSystemDefaultDevice();
		if (device != nil) {
			const char *name = [[device name] UTF8String];
			printf("PIPA_MTL2PROBE_DEVICE name=%s\n", name ? name : "?");
		} else {
			printf("PIPA_MTL2PROBE_DEVICE nil\n");
			result = 2;
		}
		fflush(stdout);
#ifdef PIPA_MTL2PROBE_AIR
		if (alias_only)
			return device ? check_padded_reads(device, make_invert_pipeline(device), "alias") : 2;
#endif
		if (device != nil) {
			if (render_clear_readback(device, NO) != 0)
				result = 3;
			if (check_no_copy(device) != 0 && result == 0)
				result = 4;
			if (render_clear_readback(device, YES) != 0 && result == 0)
				result = 5;
#ifdef PIPA_MTL2PROBE_AIR
			id<MTLComputePipelineState> state = make_invert_pipeline(device);
			if (check_swizzled_view(device, state) != 0 && result == 0)
				result = 6;
			if (check_compressed_no_copy(device, state, NO) != 0 && result == 0)
				result = 7;
			if (check_compressed_no_copy(device, state, YES) != 0 && result == 0)
				result = 9;
			const char *zero_fresh = getenv("SWEET_M2V_ZERO_FRESH_TEXTURES");
			if (zero_fresh && strcmp(zero_fresh, "1") == 0 &&
			    check_fresh_private_texture(device, state) != 0 && result == 0)
				result = 10;
			const char *shadow = getenv("SWEET_M2V_SHADOW_PADDED_READS");
			if (shadow && strcmp(shadow, "1") == 0) {
				if (check_padded_reads(device, state, "shadow") != 0 && result == 0)
					result = 8;
				compare_alias_reads();
			}
#endif
		}
		fflush(stdout);

		/* The plugin logs synchronously; let its final device line reach disk. */
		sleep(1);
		dump_file("/var/local/mtl2.log");
		dump_file("/var/local/m2v-cache/pipa-mtl2probe/pipelines.log");
		dump_file("/var/local/m2v-cache/backboardd/pipelines.log");
		printf("PIPA_MTL2PROBE_END result=%d\n", result);
		fflush(stdout);
	}
	return result;
}

#!/usr/bin/env python3
"""
Test image generation with proper model and save result
"""

import sys
import os
sys.path.append(os.path.dirname(os.path.abspath(__file__)))

import grpc
import flatbuffers
import subprocess
import time
import struct
import os
from generated.config_generated import GenerationConfigurationT, SamplerType, SeedMode

def decode_float16_to_rgb(data, width, height, channels):
    """Decode Draw Things float16 pixel data to RGB"""
    pixels = []
    
    for i in range(0, len(data), 2):
        if i + 1 >= len(data):
            break
            
        # Read as uint16 (little-endian)
        uint16_val = struct.unpack('<H', data[i:i+2])[0]
        
        # Convert float16 to float32
        sign = (uint16_val >> 15) & 0x1
        exponent = (uint16_val >> 10) & 0x1F
        fraction = uint16_val & 0x3FF
        
        if exponent == 0:
            if fraction == 0:
                f32 = 0.0
            else:
                f32 = pow(2, -14) * (fraction / 1024.0)
        elif exponent == 31:
            f32 = float('inf') if fraction == 0 else float('nan')
        else:
            f32 = pow(2, exponent - 15) * (1 + fraction / 1024.0)
            
        if sign:
            f32 = -f32
            
        # Convert from [-1, 1] to [0, 255]
        rgb = int(min(255, max(0, (f32 + 1.0) * 127.5)))
        pixels.append(rgb)
    
    # Convert to bytes
    return bytes(pixels)

def save_as_png(rgb_data, width, height):
    """Save RGB data as PNG file"""
    try:
        # Try using PIL first
        try:
            from PIL import Image
            import numpy as np
            
            # Convert bytes to numpy array
            pixels = np.frombuffer(rgb_data, dtype=np.uint8)
            
            # Handle different channel counts
            total_pixels = width * height
            if len(pixels) == total_pixels * 3:
                # RGB
                pixels = pixels.reshape((height, width, 3))
            elif len(pixels) == total_pixels * 4:
                # RGBA - take only RGB
                pixels = pixels.reshape((height, width, 4))[:, :, :3]
            elif len(pixels) == total_pixels:
                # Grayscale - expand to RGB
                pixels = pixels.reshape((height, width))
                pixels = np.stack([pixels, pixels, pixels], axis=-1)
            
            # Create image
            img = Image.fromarray(pixels, mode='RGB')
            
            # Save to bytes
            import io
            buffer = io.BytesIO()
            img.save(buffer, format='PNG')
            return buffer.getvalue()
            
        except ImportError:
            # Fall back to sips (macOS tool)
            import tempfile
            
            # Save as PPM first
            ppm_file = tempfile.NamedTemporaryFile(suffix='.ppm', delete=False)
            ppm_file.write(f'P6\n{width} {height}\n255\n'.encode())
            ppm_file.write(rgb_data)
            ppm_file.close()
            
            # Convert to PNG
            png_file = tempfile.NamedTemporaryFile(suffix='.png', delete=False)
            png_file.close()
            
            result = subprocess.run(
                ['sips', '-s', 'format', 'png', ppm_file.name, '--out', png_file.name],
                capture_output=True
            )
            
            if result.returncode == 0:
                with open(png_file.name, 'rb') as f:
                    png_data = f.read()
                
                # Clean up temp files
                os.unlink(ppm_file.name)
                os.unlink(png_file.name)
                
                return png_data
            else:
                print(f"sips conversion failed: {result.stderr.decode()}")
                return None
                
    except Exception as e:
        print(f"Error creating PNG: {e}")
        return None

def create_flatbuffer_config(model_name, width=1024, height=1024, steps=20, seed=None):
    """Create proper FlatBuffer configuration"""
    import random
    
    print(f"Creating FlatBuffer for model: {model_name}")
    print(f"  Size: {width}x{height}, Steps: {steps}")
    
    config = GenerationConfigurationT()
    
    # Set parameters (width/height in 64-pixel units)
    config.startWidth = width // 64
    config.startHeight = height // 64
    config.seed = seed if seed is not None else random.randint(0, 2**32 - 1)  # Random seed in UInt32 range
    config.steps = steps
    config.guidanceScale = 7.0
    config.strength = 1.0
    config.model = model_name  # Use the actual model name from Echo
    config.sampler = SamplerType.DPMPP2MKarras
    config.batchCount = 1
    config.batchSize = 1
    config.clipSkip = 2
    config.seedMode = SeedMode.ScaleAlike
    
    print(f"  Seed: {config.seed}")
    
    # Build FlatBuffer
    builder = flatbuffers.Builder(0)
    builder.Finish(config.Pack(builder))
    
    buf = bytes(builder.Output())
    print(f"  FlatBuffer size: {len(buf)} bytes")
    
    return buf

def get_models_from_echo(channel):
    """Get available models from Echo endpoint"""
    print("\nGetting models from Echo...", flush=True)
    
    request = bytearray()
    name = b"TestClient"
    request.append(0x0A)
    request.append(len(name))
    request.extend(name)
    
    try:
        response = channel.unary_unary(
            '/ImageGenerationService/Echo',
            request_serializer=lambda x: x,
            response_deserializer=lambda x: x
        )(bytes(request))
        
        models = []
        offset = 0
        while offset < len(response):
            if offset >= len(response):
                break
            
            tag = response[offset]
            offset += 1
            field_num = tag >> 3
            wire_type = tag & 0x07
            
            if wire_type == 2 and field_num == 2:  # files field
                if offset < len(response):
                    length = response[offset]
                    offset += 1
                    if offset + length <= len(response):
                        value = response[offset:offset+length]
                        offset += length
                        model = value.decode('utf-8', errors='ignore')
                        models.append(model)
            elif wire_type == 2:
                if offset < len(response):
                    length = response[offset]
                    offset += 1
                    offset += length
            else:
                offset += 1
        
        # Find yiffymix model
        yiffy_model = None
        for m in models:
            print(f"  - {m}")
            if 'yiffymix' in m.lower() and 'f16.ckpt' in m:
                yiffy_model = m
                print(f"    👆 Using this model!")
                
        return yiffy_model if yiffy_model else models[0] if models else None
        
    except Exception as e:
        print(f"Error getting models: {e}")
        return None

def generate_image(channel, model_name):
    """Generate image with proper request"""
    print(f"\n🎨 Generating image with model: {model_name}", flush=True)
    
    # Create FlatBuffer config with 1024x1024 and 20 steps, random seed
    import random
    seed = random.randint(0, 2**32 - 1)
    config_fb = create_flatbuffer_config(model_name, width=1024, height=1024, steps=20, seed=seed)
    print(f"  Using seed: {seed}", flush=True)
    
    # Build protobuf ImageGenerationRequest
    request = bytearray()
    
    # Field 5 (prompt) - string
    prompt = b"Draw an image of a naked anime elvish girl with a giant axe having sex with a giant fluffy cat in the ruins of an abandoned and destroyed castle rubble at golden hour with lanterns flowing nearby."
    request.append(0x2A)  # (5 << 3) | 2
    request.append(len(prompt))
    request.extend(prompt)
    
    # Field 6 (negativePrompt) - string  
    negative = b"blurry, ugly"
    request.append(0x32)  # (6 << 3) | 2
    request.append(len(negative))
    request.extend(negative)
    
    # Field 7 (configuration) - bytes (FlatBuffer)
    request.append(0x3A)  # (7 << 3) | 2
    if len(config_fb) < 128:
        request.append(len(config_fb))
    else:
        size = len(config_fb)
        while size > 127:
            request.append((size & 0x7F) | 0x80)
            size >>= 7
        request.append(size)
    request.extend(config_fb)
    
    # Field 10 (user) - string
    user = b"TestUser"
    request.append(0x52)  # (10 << 3) | 2
    request.append(len(user))
    request.extend(user)
    
    print(f"  Request size: {len(request)} bytes")
    print(f"  Prompt: {prompt.decode()}")
    print("  Calling GenerateImage...", flush=True)
    
    try:
        # Call GenerateImage
        print("  Making gRPC call...", flush=True)
        response_stream = channel.unary_stream(
            '/ImageGenerationService/GenerateImage',
            request_serializer=lambda x: x,
            response_deserializer=lambda x: x
        )(bytes(request))
        
        print("  Got response stream, starting to receive...", flush=True)
        
        print("\n  Receiving chunks...", flush=True)
        
        all_image_data = bytearray()
        chunk_count = 0
        
        import signal
        
        def timeout_handler(signum, frame):
            raise TimeoutError("Timeout waiting for chunks")
        
        # Set timeout for chunk reception
        signal.signal(signal.SIGALRM, timeout_handler)
        signal.alarm(60)  # 60 second timeout
        
        try:
            for chunk in response_stream:
                chunk_count += 1
                print(f"  Chunk {chunk_count}: {len(chunk)} bytes", end="", flush=True)
                signal.alarm(60)  # Reset timeout for each chunk
            
            # Parse chunk to find image data
            offset = 0
            while offset < len(chunk):
                if offset >= len(chunk):
                    break
                
                tag = chunk[offset]
                offset += 1
                field_num = tag >> 3
                wire_type = tag & 0x07
                
                if wire_type == 2:  # length-delimited
                    # Parse varint length
                    length = 0
                    shift = 0
                    while offset < len(chunk):
                        byte = chunk[offset]
                        offset += 1
                        length |= (byte & 0x7F) << shift
                        if (byte & 0x80) == 0:
                            break
                        shift += 7
                    
                    if offset + length <= len(chunk):
                        value = chunk[offset:offset+length]
                        offset += length
                        
                        if field_num == 1:  # generatedImages field
                            all_image_data.extend(value)
                            print(f" - Found image data: {len(value)} bytes", end="", flush=True)
                        elif field_num == 4:  # previewImage field
                            print(f" - Preview: {len(value)} bytes", end="", flush=True)
                    else:
                        break
                else:
                    # Skip other wire types
                    if wire_type == 0:  # varint
                        while offset < len(chunk) and (chunk[offset] & 0x80):
                            offset += 1
                        offset += 1
                    elif wire_type == 1:  # 64-bit
                        offset += 8
                    elif wire_type == 5:  # 32-bit
                        offset += 4
            
                print(flush=True)  # newline
        finally:
            signal.alarm(0)  # Cancel timeout
        
        print(f"\n  Total chunks: {chunk_count}")
        print(f"  Total image data: {len(all_image_data)} bytes")
        
        # Save image if we got data
        if all_image_data:
            # Check if it's Draw Things format (68-byte header + float16 data)
            if len(all_image_data) >= 68:
                # Parse Draw Things header
                import struct
                header = struct.unpack('<' + 'I' * 17, all_image_data[:68])
                width = header[6]
                height = header[7]
                channels = header[8]
                
                expected_size = 68 + (width * height * channels * 2)
                
                if len(all_image_data) == expected_size:
                    print(f"\n  Draw Things format detected: {width}x{height}x{channels}")
                    
                    # Decode float16 to RGB
                    pixel_data = all_image_data[68:]
                    rgb_data = decode_float16_to_rgb(pixel_data, width, height, channels)
                    
                    if rgb_data:
                        # Convert to PNG
                        png_data = save_as_png(rgb_data, width, height)
                        if png_data:
                            filename = f"generated_fox_{int(time.time())}.png"
                            with open(filename, 'wb') as f:
                                f.write(png_data)
                            print(f"\n✅ Saved decoded image to: {filename}")
                            print(f"   Image size: {width}x{height}")
                            return True
                    else:
                        print("\n❌ Failed to decode float16 data")
            
            # Fallback for other formats
            if all_image_data[:4] == b'\x89PNG':
                filename = "generated_fox.png"
            elif all_image_data[:2] == b'\xff\xd8':
                filename = "generated_fox.jpg"
            else:
                filename = "generated_fox.bin"
                print(f"  Unknown format. First bytes: {all_image_data[:20].hex()}")
            
            with open(filename, 'wb') as f:
                f.write(all_image_data)
            
            print(f"\n✅ Saved raw data to: {filename}")
            print(f"   File size: {len(all_image_data)} bytes")
            
            return True
        else:
            print("\n❌ No image data received")
            return False
            
    except TimeoutError as e:
        print(f"\n❌ Timeout: {e}")
        return False
    except grpc.RpcError as e:
        print(f"\n❌ Generation failed: {e.code()} - {e.details()}")
        if hasattr(e, 'debug_error_string'):
            print(f"  Debug: {e.debug_error_string()}")
        return False
    except Exception as e:
        print(f"\n❌ Unexpected error: {type(e).__name__}: {e}")
        import traceback
        traceback.print_exc()
        return False

def main():
    print("Draw Things gRPC Image Generation Test")
    print("="*60)
    
    # Check if server is already running
    print("\nChecking for existing gRPC server...", flush=True)
    try:
        test_channel = grpc.insecure_channel('localhost:7888')
        test_stub = test_channel.unary_unary(
            '/ImageGenerationService/Echo',
            request_serializer=lambda x: x,
            response_deserializer=lambda x: x
        )
        # Try a quick echo to see if server is up
        test_request = bytearray()
        test_request.append(0x0A)
        test_request.append(4)
        test_request.extend(b"test")
        test_stub(bytes(test_request), timeout=1)
        test_channel.close()
        print("Server already running, using existing server", flush=True)
        server = None
    except:
        # Start server
        print("Starting gRPC server...", flush=True)
        server = subprocess.Popen([
            'gRPCServerCLI-macOS',
            os.path.expanduser('~/Library/Containers/com.liuliu.draw-things/Data/Documents/Models'),
            '-p', '7888',
            '--no-tls',
            '--model-browser',
            '--debug'
        ], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        
        print("Waiting for server to start...", flush=True)
        # Wait for server to be ready
        for i in range(10):
            time.sleep(1)
            try:
                test_channel = grpc.insecure_channel('localhost:7888')
                test_stub = test_channel.unary_unary(
                    '/ImageGenerationService/Echo',
                    request_serializer=lambda x: x,
                    response_deserializer=lambda x: x
                )
                test_request = bytearray()
                test_request.append(0x0A)
                test_request.append(4)
                test_request.extend(b"test")
                test_stub(bytes(test_request), timeout=1)
                test_channel.close()
                print(f"Server ready after {i+1} seconds", flush=True)
                break
            except:
                if i == 9:
                    print("\n⚠️  Server failed to start. Please start it manually:", flush=True)
                    print("  gRPCServerCLI-macOS ~/Library/Containers/com.liuliu.draw-things/Data/Documents/Models -p 7888 --no-tls --model-browser", flush=True)
                    print("\nContinuing anyway...", flush=True)
    
    # Connect
    channel = grpc.insecure_channel(
        'localhost:7888',
        options=[
            ('grpc.max_receive_message_length', 100 * 1024 * 1024),
            ('grpc.max_send_message_length', 100 * 1024 * 1024),
        ]
    )
    
    try:
        # Get models
        model = get_models_from_echo(channel)
        
        if not model:
            print("\n⚠️  No models found, using default")
            model = "yiffymix_v62noobxl_f16.ckpt"
        
        # Generate image
        success = generate_image(channel, model)
        
        if success:
            print("\n🎉 SUCCESS! Image generated and saved!")
        else:
            print("\n❌ Failed to generate image")
            
    finally:
        channel.close()
        if server:
            server.terminate()
            
            # Get server logs
            try:
                output, _ = server.communicate(timeout=1)
                print("\nServer logs (last 500 chars):")
                logs = output.decode('utf-8')
                print(logs[-500:] if len(logs) > 500 else logs)
            except:
                pass
        else:
            print("\nUsed existing server, not terminating")

if __name__ == "__main__":
    try:
        import grpc
        import flatbuffers
    except ImportError:
        print("❌ Install: pip install grpcio flatbuffers")
        sys.exit(1)
    
    main()
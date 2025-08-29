#!/usr/bin/env python3
"""
Test that mimics EXACTLY what Swift should send with the fixes
"""

import sys
import os
import struct
import http.client

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import flatbuffers
from generated.config_generated import GenerationConfigurationT, SamplerType, SeedMode

def test_swift_fixed_request():
    """Test request matching what Swift SHOULD send now"""
    
    # Create FlatBuffer config using the T class API (same as working Python)
    config = GenerationConfigurationT()
    config.startWidth = 16  # 1024/64
    config.startHeight = 16
    config.seed = 42
    config.steps = 20
    config.guidanceScale = 7.0
    config.strength = 1.0
    config.model = "yiffymix_v62noobxl_f16.ckpt"
    config.sampler = SamplerType.DPMPP2MKarras
    config.batchCount = 1
    config.batchSize = 1
    config.seedMode = SeedMode.ScaleAlike
    config.clipSkip = 2
    
    # Build FlatBuffer
    builder = flatbuffers.Builder(0)
    builder.Finish(config.Pack(builder))
    fb_config = bytes(builder.Output())
    
    print(f"FlatBuffer config: {len(fb_config)} bytes")
    
    # Build protobuf request with CORRECT field numbers
    request = bytearray()
    
    # Field 5: prompt (NOT field 1!)
    prompt = b"Generate an image of an owl in a wizard outfit"
    request.append(0x2A)  # (5 << 3) | 2
    request.append(len(prompt))
    request.extend(prompt)
    
    # Field 6: negativePrompt (NOT field 2!)
    request.append(0x32)  # (6 << 3) | 2
    request.append(0x00)  # empty
    
    # Field 7: configuration (NOT field 10!)
    request.append(0x3A)  # (7 << 3) | 2
    # Varint encode length
    fb_len = len(fb_config)
    if fb_len < 128:
        request.append(fb_len)
    else:
        while fb_len >= 0x80:
            request.append((fb_len & 0x7F) | 0x80)
            fb_len >>= 7
        request.append(fb_len)
    request.extend(fb_config)
    
    # Field 10: user
    user = b"AriApp"
    request.append(0x52)  # (10 << 3) | 2
    request.append(len(user))
    request.extend(user)
    
    print(f"Request size: {len(request)} bytes")
    print(f"Fields used: 5 (prompt), 6 (negative), 7 (config), 10 (user)")
    
    # Add gRPC framing
    grpc_message = bytearray()
    grpc_message.append(0x00)  # Not compressed
    grpc_message.extend(struct.pack('>I', len(request)))
    grpc_message.extend(request)
    
    print(f"gRPC message: {len(grpc_message)} bytes")
    
    # Send to server
    print("\nSending to Draw Things server...")
    conn = http.client.HTTPConnection('127.0.0.1', 7888, timeout=60)
    
    headers = {
        'Content-Type': 'application/grpc',
        'TE': 'trailers',
        'Accept-Encoding': 'identity'
    }
    
    try:
        conn.request('POST', '/ImageGenerationService/GenerateImage', grpc_message, headers)
        response = conn.getresponse()
        data = response.read()
        
        print(f"Response status: {response.status}")
        print(f"Response size: {len(data)} bytes")
        
        if len(data) < 200:
            if b'grpc-status: 13' in data:
                print("❌ Still getting error 13")
                print(f"Response: {data.hex()}")
            elif b'grpc-status: 0' in data:
                print("✅ SUCCESS! Server accepted the request")
            else:
                print(f"Response: {data.hex()[:200]}...")
        else:
            print("✅ SUCCESS! Got large response (likely an image)")
            
            # Check for PNG
            if len(data) > 5:
                msg_len = struct.unpack('>I', data[1:5])[0]
                msg_data = data[5:5+msg_len] if len(data) >= 5+msg_len else data[5:]
                
                # Parse protobuf to find image
                offset = 0
                while offset < len(msg_data):
                    tag = msg_data[offset]
                    offset += 1
                    field_num = tag >> 3
                    wire_type = tag & 0x07
                    
                    if wire_type == 2:  # length-delimited
                        # Parse varint length
                        length = 0
                        shift = 0
                        while offset < len(msg_data):
                            byte = msg_data[offset]
                            offset += 1
                            length |= (byte & 0x7F) << shift
                            if (byte & 0x80) == 0:
                                break
                            shift += 7
                        
                        if offset + length <= len(msg_data):
                            value = msg_data[offset:offset+length]
                            if field_num == 1:  # image field
                                print(f"  Found image data: {len(value)} bytes")
                                if value[:4] == b'\x89PNG':
                                    print("  ✅ It's a PNG image!")
                                    with open("test_swift_fix_output.png", "wb") as f:
                                        f.write(value)
                                    print("  Saved to test_swift_fix_output.png")
                            offset += length
                        else:
                            break
    finally:
        conn.close()

print("Testing Swift fix - using correct protobuf field numbers")
print("=" * 60)
test_swift_fixed_request()
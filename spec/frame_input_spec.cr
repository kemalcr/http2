require "spec"
require "../src/http2"

private def example_frames
  preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".to_slice
  settings = Bytes[0, 0, 0, 4, 0, 0, 0, 0, 0]
  priority = Bytes[0, 0, 5, 2, 0, 0, 0, 0, 3, 0, 0, 0, 1, 15]
  update = Bytes[0, 0, 4, 8, 0, 0, 0, 0, 0, 0, 0, 1, 0]
  # The DATA payload itself contains bytes that look like a frame.
  data = Bytes[0, 0, 13, 0, 0, 0, 0, 0, 1] + update
  final = Bytes[0, 0, 0, 0, 1, 0, 0, 0, 1]
  preface + settings + priority + data + update + final
end

private def verify_frame_input(chunks, expected)
  input = Kemal::HTTP2::FrameInput.new
  received = IO::Memory.new
  headers = [] of UInt8
  chunks.each do |chunk|
    input.feed(chunk) do |part, payload_size|
      part.empty?.should be_false
      if payload_size
        payload_size.should eq((part[0].to_i << 16) | (part[1].to_i << 8) | part[2].to_i)
        part.size.should be >= 9
        headers << part[3]
        case part[3]
        when LibKemalH2::PRIORITY      then part.size.should eq(14)
        when LibKemalH2::WINDOW_UPDATE then part.size.should eq(13)
        end
      end
      received.write(part)
    end
  end
  received.to_slice.should eq(expected)
  headers.should eq([4, 2, 0, 8, 0])
end

describe Kemal::HTTP2::FrameInput do
  it "preserves frame boundaries at every possible single split" do
    bytes = example_frames
    (0..bytes.size).each do |i|
      verify_frame_input({bytes[0, i], bytes + i}, bytes)
    end
  end

  it "handles successive fragments including byte-at-a-time reads" do
    bytes = example_frames
    (1..15).each do |width|
      chunks = [] of Bytes
      offset = 0
      while offset < bytes.size
        n = Math.min(bytes.size - offset, width)
        chunks << bytes[offset, n]
        offset += n
      end
      verify_frame_input(chunks, bytes)
    end
  end

  it "tracks incomplete payloads across split headers and clears the flag at a frame boundary" do
    input = Kemal::HTTP2::FrameInput.new
    input.feed(Bytes.new(24)) { }
    frame = Bytes[0, 0, 3, 0, 0, 0, 0, 0, 1, 42, 43, 44]
    (0..9).each do |offset|
      states = [] of Bool
      {frame[0, offset], frame[offset, 10 - offset], (frame + 10) + frame}.each do |chunk|
        input.feed(chunk) { |_, size| states << input.fragmented? if size }
      end
      states.should eq([true, false])
    end
  end

  it "streams a full-size DATA frame directly from the input slice" do
    input = Kemal::HTTP2::FrameInput.new
    input.feed(Bytes.new(24)) { |_, payload_size| payload_size.should be_nil }
    packet = Bytes[0, 64, 0, 0, 1, 0, 0, 0, 1] + Bytes.new(16_384, 0x2a_u8)
    calls = 0
    input.feed(packet) do |part, payload_size|
      payload_size.should eq(16_384)
      part.to_unsafe.should eq(packet.to_unsafe)
      part.size.should eq(packet.size)
      calls += 1
    end
    calls.should eq(1)
  end
end

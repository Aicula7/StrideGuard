import Foundation
struct V2PacketReader {
    let bytes: [UInt8]
    init?(_ data: Data) {
        let b = Array(data)
        guard b.count == 20, b[0] == 0x47, b[1] == 0x53,
              b[2] == 2, (1...8).contains(b[3]) else { return nil }
        bytes = b
    }
    func u8(_ i: Int) -> UInt8 { bytes[i] }
    func u16(_ i: Int) -> UInt16 {
        UInt16(bytes[i]) | (UInt16(bytes[i+1]) << 8)
    }
    func i16(_ i: Int) -> Int16 { Int16(bitPattern: u16(i)) }
    func u32(_ i: Int) -> UInt32 {
        UInt32(u16(i)) | (UInt32(u16(i+2)) << 16)
    }
}

struct V2AlertDeduplicator {
    private var latest: [UInt32: UInt32] = [:]
    mutating func accept(boot: UInt32, sequence: UInt32) -> Bool {
        if let previous = latest[boot] {
            let advance = sequence &- previous
            guard advance != 0 && advance < 0x80000000 else { return false }
        }
        latest[boot] = sequence
        return true
    }
}


var b = [UInt8](repeating: 0, count: 20)
b[0]=0x47; b[1]=0x53; b[2]=2; b[3]=7
b[4]=0x78; b[5]=0x56; b[6]=0x34; b[7]=0x12
b[8]=42; b[12]=7; b[16]=180; b[18]=0x6A; b[19]=0xFF
let p = V2PacketReader(Data(b))!
precondition(p.u8(3)==7 && p.u32(4)==0x12345678)
precondition(p.u32(8)==42 && p.u32(12)==7 && p.u16(16)==180 && p.i16(18)==(-150))
precondition(V2PacketReader(Data(b.dropLast())) == nil)
b[2]=1; precondition(V2PacketReader(Data(b)) == nil)
b[2]=2; b[3]=9; precondition(V2PacketReader(Data(b)) == nil)
var d=V2AlertDeduplicator()
precondition(d.accept(boot:42,sequence:1))
precondition(!d.accept(boot:42,sequence:1))
precondition(d.accept(boot:42,sequence:2))
precondition(!d.accept(boot:42,sequence:1))
precondition(d.accept(boot:43,sequence:1))
precondition(d.accept(boot:44,sequence:UInt32.max))
precondition(d.accept(boot:44,sequence:0))
print("PASS packet validation, little-endian signed decoding, duplicate rejection, repeat events, reboot and wraparound")

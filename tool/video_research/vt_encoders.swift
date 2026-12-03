// VideoToolbox encoders on this machine and whether each is hardware (docs/27).
import VideoToolbox
var list: CFArray?
VTCopyVideoEncoderList(nil, &list)
for case let e as [String: Any] in (list as? [Any]) ?? [] {
  let name = e[kVTVideoEncoderList_EncoderName as String] as? String ?? "?"
  let codec = (e[kVTVideoEncoderList_CodecType as String] as? NSNumber)?.uint32Value ?? 0
  let fourcc = String(bytes: withUnsafeBytes(of: codec.bigEndian) { Array($0) }, encoding: .ascii) ?? "?"
  let hw = e[kVTVideoEncoderList_IsHardwareAccelerated as String] as? Bool ?? false
  print("\(fourcc) hw=\(hw) \(name)")
}

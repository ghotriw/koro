#!/usr/bin/env swift
import Foundation
import AVFoundation
import Accelerate

struct Word { let text: String; let range: NSRange }
struct Feature { let values: [Float] }
struct WordMark { let range: NSRange; let time: Double }
struct PhonemeMark { let range: NSRange; let time: Double; let symbol: String }

func die(_ s: String) -> Never { fputs("error: \(s)\n", stderr); exit(1) }
func log(_ s: String) { print(s); fflush(stdout) }

func words(_ text: String) -> [Word] {
    let ns = text as NSString
    let re = try! NSRegularExpression(pattern: "[\\p{L}\\p{N}]+(?:['’][\\p{L}\\p{N}]+)*")
    return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
        Word(text: ns.substring(with: $0.range), range: $0.range)
    }
}

func readMono16k(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let format = file.processingFormat
    let capacity = AVAudioFrameCount(file.length)
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { throw NSError(domain: "AVSpeechDTW", code: 1) }
    try file.read(into: buffer)
    guard let channels = buffer.floatChannelData else { throw NSError(domain: "AVSpeechDTW", code: 2, userInfo: [NSLocalizedDescriptionKey: "Expected float PCM audio"]) }
    let n = Int(buffer.frameLength), c = Int(format.channelCount)
    var mono = [Float](repeating: 0, count: n)
    for ch in 0..<c { for i in 0..<n { mono[i] += channels[ch][i] / Float(c) } }
    let rate = format.sampleRate
    if abs(rate - 16000) < 1 { return mono }
    let outCount = Int(Double(n) * 16000 / rate)
    var out = [Float](repeating: 0, count: outCount)
    for i in 0..<outCount {
        let x = Double(i) * rate / 16000, lo = min(Int(x), n - 1), hi = min(lo + 1, n - 1)
        let f = Float(x - Double(lo)); out[i] = mono[lo] * (1 - f) + mono[hi] * f
    }
    return out
}

func synthesize(_ text: String, voice: String) throws -> (URL, [WordMark], [PhonemeMark]) {
    let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
    let input=dir.appendingPathComponent("transcript.txt"), audio=dir.appendingPathComponent("reference.wav"), marks=dir.appendingPathComponent("marks.tsv")
    try text.write(to:input,atomically:true,encoding:.utf8)
    let exe=URL(fileURLWithPath:CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent(".espeak_bridge")
    let process=Process(); process.executableURL=exe; process.arguments=[input.path,voice,audio.path,marks.path]
    try process.run(); process.waitUntilExit()
    guard process.terminationStatus==0 else { throw NSError(domain:"eSpeak",code:Int(process.terminationStatus),userInfo:[NSLocalizedDescriptionKey:"eSpeak bridge failed"]) }
    let lines=try String(contentsOf:marks,encoding:.utf8).split(whereSeparator:\.isNewline)
    var wordMarks=[WordMark](), phonemeMarks=[PhonemeMark]()
    for line in lines {
        let p=line.split(separator:"\t",omittingEmptySubsequences:false)
        guard p.count==5,let type=Int(p[0]),let loc=Int(p[1]),let len=Int(p[2]),let ms=Double(p[3]) else{continue}
        let range=NSRange(location:max(0,loc-1),length:max(1,len)),time=ms/1000
        if type==1 { wordMarks.append(WordMark(range:range,time:time)) }
        else if type==7 { phonemeMarks.append(PhonemeMark(range:range,time:time,symbol:String(p[4]))) }
    }
    return (audio,wordMarks,phonemeMarks)
}

func resample(_ x: [Float], from rate: Double) -> [Float] {
    guard abs(rate - 16000) > 1 else { return x }
    let count = Int(Double(x.count) * 16000 / rate)
    return (0..<count).map { i in
        let p = Double(i) * rate / 16000, a = min(Int(p), x.count - 1), b = min(a + 1, x.count - 1)
        return x[a] * Float(1 - (p - Double(a))) + x[b] * Float(p - Double(a))
    }
}

func fft(_ realIn: [Float]) -> [Float] {
    let n = realIn.count
    var re = realIn, im = [Float](repeating: 0, count: n)
    var j = 0
    for i in 1..<n {
        var bit = n >> 1
        while j & bit != 0 { j ^= bit; bit >>= 1 }
        j ^= bit
        if i < j { re.swapAt(i,j); im.swapAt(i,j) }
    }
    var len = 2
    while len <= n {
        let angle = -2 * Double.pi / Double(len), wr0 = Float(cos(angle)), wi0 = Float(sin(angle))
        for base in stride(from: 0, to: n, by: len) {
            var wr: Float = 1, wi: Float = 0
            for k in 0..<(len/2) {
                let u = base+k, v = u+len/2
                let tr = wr*re[v] - wi*im[v], ti = wr*im[v] + wi*re[v]
                re[v] = re[u]-tr; im[v] = im[u]-ti; re[u] += tr; im[u] += ti
                let nw = wr*wr0 - wi*wi0; wi = wr*wi0 + wi*wr0; wr = nw
            }
        }
        len <<= 1
    }
    return (0...(n/2)).map { i in re[i]*re[i] + im[i]*im[i] }
}

func hzMel(_ hz: Double) -> Double { 2595 * log10(1 + hz / 700) }
func melHz(_ mel: Double) -> Double { 700 * (pow(10, mel / 2595) - 1) }

func features(_ samples: [Float]) -> [Feature] {
    let size = 512, win = 400, hop = 160, bins = size/2+1, filters = 26, coeffs = 13
    let lo = hzMel(0), hi = hzMel(7600)
    let points = (0...(filters+1)).map { melHz(lo + (hi-lo) * Double($0) / Double(filters+1)) }
        .map { min(bins-1, max(0, Int(Double(size) * $0 / 16000))) }
    let frameCount = max(1, (samples.count + hop - 1) / hop)
    var result: [Feature] = []; result.reserveCapacity(frameCount)
    for (frameIndex, start) in stride(from: 0, to: max(samples.count,1), by: hop).enumerated() {
        var frame = [Float](repeating: 0, count: size)
        for i in 0..<win where start+i < samples.count {
            let phase = 2.0 * Double.pi * Double(i) / Double(win - 1)
            let window = Float(0.54 - 0.46 * cos(phase))
            frame[i] = samples[start+i] * window
        }
        let power = fft(frame)
        var mel = [Double](repeating: 0, count: filters)
        for m in 0..<filters {
            let a=points[m], b=max(points[m]+1, points[m+1]), c=max(points[m+1]+1, points[m+2])
            if a < b { for k in a..<min(b,bins) { mel[m] += Double(power[k]) * Double(k-a)/Double(b-a) } }
            if b < c { for k in b..<min(c,bins) { mel[m] += Double(power[k]) * Double(c-k)/Double(c-b) } }
            mel[m] = log(max(mel[m], 1e-10))
        }
        var v = [Float](repeating: 0, count: coeffs)
        for c in 0..<coeffs {
            var sum = 0.0
            for m in 0..<filters { sum += mel[m] * cos(Double.pi * Double(c) * (Double(m)+0.5) / Double(filters)) }
            v[c] = Float(sum)
        }
        result.append(Feature(values: v))
        if frameIndex > 0 && frameIndex % 5000 == 0 {
            log("[mfcc] \(frameIndex)/\(frameCount) frames (\(frameIndex * 100 / frameCount)%)")
        }
    }
    return result
}

func distance(_ a: Feature, _ b: Feature) -> Float {
    var s: Float = 0
    for i in 1..<a.values.count { let d=a.values[i]-b.values[i]; s += d*d }
    return sqrt(s)
}

func lastActiveFrame(_ samples: [Float], from startFrame: Int, through endFrame: Int, thresholdDB: Float = -40) -> Int? {
    let threshold=pow(10,thresholdDB/20), hop=160
    let lo=max(0,startFrame), hi=min(endFrame,(samples.count+hop-1)/hop)
    guard hi>lo else{return nil}
    for frame in stride(from:hi-1,through:lo,by:-1) {
        let a=frame*hop,b=min(samples.count,a+hop)
        guard b>a else{continue}
        var energy:Float=0
        for i in a..<b { energy += samples[i]*samples[i] }
        let rms=sqrt(energy/Float(b-a))
        if rms>=threshold { return frame+1 }
    }
    return nil
}

func dtw(_ ref: [Feature], _ src: [Feature], radius: Int, centers: [Int]? = nil) -> [Int] {
    let n=ref.count, m=src.count, inf=Float.greatestFiniteMagnitude/4
    let width=2*radius+1
    var back=[UInt8](repeating: 0,count:(n*width+3)/4)
    var prev=[Float](repeating: inf,count:m)
    var cur=[Float](repeating: inf,count:m)
    for i in 0..<n {
        let center = centers?[i] ?? (n > 1 ? Int(Double(i)*Double(m-1)/Double(n-1)) : 0)
        let l=max(0,center-radius), r=min(m-1,center+radius)
        if l>0 { cur[l-1]=inf }
        for j in l...r { cur[j]=inf }
        for j in l...r {
            let cost=distance(ref[i],src[j])
            if i==0 && j==0 { cur[j]=cost; continue }
            var best=inf; var move:UInt8=255
            if i>0 && j>0 && prev[j-1]<best { best=prev[j-1]; move=0 }
            if i>0 && prev[j]<best { best=prev[j]; move=1 }
            if j>0 && cur[j-1]<best { best=cur[j-1]; move=2 }
            if best<inf {
                cur[j]=best+cost
                let cell=i*width+(j-l), shift=(cell & 3)*2
                back[cell >> 2] = (back[cell >> 2] & ~(UInt8(3) << shift)) | (move << shift)
            }
        }
        swap(&prev,&cur)
        if i % 500 == 0 { log("[dtw] \(i)/\(n) reference frames") }
    }
    var i=n-1, j=m-1, path=[Int](repeating:0,count:n)
    while i>=0 && j>=0 {
        path[i]=j
        if i==0 && j==0 { break }
        let center = centers?[i] ?? (n > 1 ? Int(Double(i)*Double(m-1)/Double(n-1)) : 0)
        let l=max(0,center-radius), idx=i*width+(j-l)
        guard idx>=0 && idx<n*width else { break }
        let move=(back[idx >> 2] >> ((idx & 3)*2)) & 3
        switch move { case 0: i-=1; j-=1; case 1: i-=1; case 2: j-=1; default: break }
    }
    if i>0 { for k in 0..<i { path[k]=path[i] } }
    return path
}

func main() throws {
    guard CommandLine.arguments.count >= 4 else { die("Usage: avspeech_dtw.sh AUDIO TRANSCRIPT.txt tokens.json [espeak-voice] [--radius-seconds 45]") }
    let args=CommandLine.arguments, audioURL=URL(fileURLWithPath:args[1]), textURL=URL(fileURLWithPath:args[2]), outURL=URL(fileURLWithPath:args[3])
    let text=try String(contentsOf:textURL,encoding:.utf8), wordList=words(text)
    guard !wordList.isEmpty else { die("No words found in transcript") }
    let voice = args.count > 4 && !args[4].hasPrefix("--") ? args[4] : "en-us"
    log("[tts] synthesizing \(wordList.count) words with eSpeak voice \(voice)")
    let (refURL, markers, phonemes)=try synthesize(text,voice:voice)
    let markerCount=markers.count
    guard markerCount >= Int(Double(wordList.count)*0.8) else {
        throw NSError(domain:"AVSpeechDTW",code:5,userInfo:[NSLocalizedDescriptionKey:"Only \(markerCount)/\(wordList.count) word markers were generated; refusing to align truncated speech"])
    }
    let refAudio=try readMono16k(refURL)
    log("[audio] reading source")
    let srcAudio=try readMono16k(audioURL)
    log("[mfcc] extracting features")
    let rf=features(refAudio), sf=features(srcAudio)
    log("[dtw] \(rf.count) reference frames × \(sf.count) source frames")
    let radiusSeconds: Double = {
        if let i=args.firstIndex(of:"--radius-seconds"), i+1<args.count, let v=Double(args[i+1]) { return v }
        return 45
    }()
    log("[dtw] global pass, ±\(radiusSeconds)s")
    let path=dtw(rf,sf,radius:max(100,Int(radiusSeconds*100)))
    var wordStarts=[Int?](repeating:nil,count:wordList.count)
    var phonemeEnds=[Int?](repeating:nil,count:wordList.count)
    for i in wordList.indices {
        let word=wordList[i]
        if let mark=markers.first(where: { $0.range.location >= word.range.location && $0.range.location < NSMaxRange(word.range) }) {
            let frame=max(0,min(rf.count-1,Int(mark.time*100)))
            wordStarts[i]=max(0,min(sf.count-1,path[frame]))
        }
        let inWord=phonemes.filter {
            $0.range.location >= word.range.location && $0.range.location < NSMaxRange(word.range) &&
            !$0.symbol.trimmingCharacters(in:.whitespacesAndNewlines).hasPrefix("_")
        }
        if let last=inWord.last {
            let following=phonemes.first(where:{$0.time > last.time})?.time
            let phonemeDuration=following.map{min(0.25,max(0.03,$0-last.time))} ?? 0.12
            let endFrame=min(rf.count-1,Int((last.time+phonemeDuration)*100))
            phonemeEnds[i]=max(0,min(sf.count-1,path[endFrame]))
        }
    }
    // Keep exact eSpeak timings where available; interpolate only event gaps.
    for i in wordStarts.indices where wordStarts[i] == nil {
        let left=(0..<i).reversed().first(where:{wordStarts[$0] != nil})
        let right=((i+1)..<wordStarts.count).first(where:{wordStarts[$0] != nil})
        if let left,let right,let a=wordStarts[left],let b=wordStarts[right] { wordStarts[i]=a+(b-a)*(i-left)/(right-left) }
        else if let left,let a=wordStarts[left] { wordStarts[i]=a+max(1,wordList[i].text.count*3) }
        else if let right,let b=wordStarts[right] { wordStarts[i]=max(0,b-max(1,wordList[i].text.count*3)) }
        else { wordStarts[i]=0 }
    }
    let tokens: [[String:Any]] = wordList.enumerated().map { index, word in
        let start=wordStarts[index] ?? 0
        let next=index+1<wordStarts.count ? wordStarts[index+1] : nil
        let upper=min(sf.count,next ?? start+max(8,word.range.length*4))
        let fallback=max(start+1,upper)
        let candidate=phonemeEnds[index].map{min(upper,max(start+1,$0))} ?? fallback
        let end=lastActiveFrame(srcAudio,from:start,through:candidate) ?? candidate
        return ["word":word.text,"nsRange":[word.range.location,word.range.length],"startTime":Double(start)*0.01,"endTime":Double(end)*0.01]
    }
    try FileManager.default.createDirectory(at:outURL.deletingLastPathComponent(),withIntermediateDirectories:true)
    let data=try JSONSerialization.data(withJSONObject:tokens,options:[.prettyPrinted,.sortedKeys])
    try data.write(to:outURL)
    log("[done] wrote \(tokens.count)/\(wordList.count) words to \(outURL.path)")
}

do { try main() } catch { die(error.localizedDescription) }

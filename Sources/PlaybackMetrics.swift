import Foundation
import AudioToolbox

// One receiver-wide target keeps simultaneous streams on the same clock.
// Change the lead on recovery only. The drift controller follows decay gradually.
struct BufferMargin {
    private(set) var extraMS = 0
    private var nextDecay = 0.0
    private var lastIncrease = -Double.infinity

    mutating func missed(now:Double, baseMS:Int) {
        nextDecay = now + 10
        guard now - lastIncrease >= 1 else { return }
        lastIncrease = now
        extraMS = min(extraMS + 10, 40, max(0,100 - baseMS))
    }

    mutating func advance(now:Double) {
        guard extraMS > 0, now >= nextDecay else { return }
        extraMS = max(0,extraMS - 5)
        nextDecay = now + 5
    }
}

// Render-thread only. Limit churn from short-lived object IDs between reports.
final class InputMeters {
    struct Key: Hashable {
        let stream:String
        let object:String
        let type:Int
    }
    private var peaks = [Key:Float]()
    private var truncated = false
    private var lfeBlocks = 0
    private var lfePeak:Float = 0
    private var lfeAfterGain:Float = 0
    private var invalid = 0

    func observe(stream:String, object:String, type:Int, peak:Float, gain:Float?) {
        let key = Key(stream:stream,object:object,type:type)
        if !peak.isFinite { invalid += 1 }
        let value = peak.isFinite ? peak : 0
        if peaks.count < 128 || peaks[key] != nil {
            peaks[key] = max(peaks[key] ?? 0,value)
        } else { truncated = true }
        if type == 16 {
            lfeBlocks += 1
            lfePeak = max(lfePeak,value)
            lfeAfterGain = max(lfeAfterGain,value * (gain ?? 0))
        }
    }

    func report(output:[Float], labels:[AudioChannelLabel])->String {
        let lfe = labels.firstIndex(of:kAudioChannelLabel_LFEScreen).map { String(output[$0]) } ?? "n/a"
        let details = peaks.map { "\($0.key.stream):\($0.key.object):\($0.key.type):\($0.value)" }.sorted().joined(separator:",")
        let summary = "lfe_blocks=\(lfeBlocks) lfe_input=\(lfePeak) lfe_gain_peak=\(lfeAfterGain) lfe_output=\(lfe) invalid_pcm_blocks=\(invalid) input_truncated=\(truncated) input_peaks=\(details.isEmpty ? "-" : details)"
        peaks.removeAll(keepingCapacity:true)
        truncated=false
        lfeBlocks=0
        lfePeak=0
        lfeAfterGain=0
        invalid=0
        return summary
    }
}

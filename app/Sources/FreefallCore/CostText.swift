import Foundation

/// What a task cost, in words, from the brain's `cost` and `today` on
/// task.updated. The brain prices the turns (src/freefall/pricing.py); this
/// only says it. A model with no known price shows its token counts, never a
/// dollar figure, and a model on this Mac is free.
public enum CostText {
    /// $1.23 from a dollar up; below it two significant digits, so a
    /// sub-cent amount still says something: $0.043, $0.0012. Same as the
    /// brain's pricing.dollars.
    public static func dollars(_ usd: Double) -> String {
        guard usd > 0 else { return "$0" }
        if usd >= 0.995 { return String(format: "$%.2f", usd) }
        let places = min(8, max(2, 1 - Int(floor(log10(usd)))))
        let text = String(format: "%.\(places)f", usd)
        guard (Double(text) ?? 0) > 0 else { return "under $0.00000001" }
        let parts = text.split(separator: ".", maxSplits: 1).map(String.init)
        var fraction = parts.count > 1 ? parts[1] : "00"
        while fraction.count > 2 && fraction.hasSuffix("0") { fraction.removeLast() }
        return "$\(parts[0]).\(fraction)"
    }

    /// 12,345: grouped the same way in every locale, like the amounts.
    public static func count(_ n: Int) -> String {
        let digits = String(max(0, n))
        var out = ""
        for (i, ch) in digits.enumerated() {
            if i > 0 && (digits.count - i) % 3 == 0 { out.append(",") }
            out.append(ch)
        }
        return out
    }

    /// One task: "$0.001", "free, on this Mac", or its tokens when the
    /// model has no known price.
    public static func task(_ c: TaskCost) -> String {
        if c.local { return "free, on this Mac" }
        if let usd = c.usd { return dollars(usd) }
        let read = c.tokens_in + c.tokens_cached + c.tokens_stored
        return "\(count(read)) tokens in, \(count(c.tokens_out)) out, no known price"
    }

    /// Today's total: the priced amount, and the tokens that had no price.
    public static func today(_ d: DayCost) -> String {
        let unpriced = "\(count(d.unpriced_tokens)) tokens with no known price"
        if d.unpriced_tokens == 0 { return dollars(d.usd) }
        return d.usd > 0 ? "\(dollars(d.usd)) and \(unpriced)" : unpriced
    }
}

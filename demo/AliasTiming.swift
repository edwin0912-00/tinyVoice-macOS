import Foundation

@main enum AliasTiming {
    static func main() {
        var glossary = TermFixer.defaultGlossary
        glossary.aliases["каравелу"] = "Caravela"
        let fixer = TermFixer(glossary: glossary)
        let input = "Ми тестували каравелу, а потім пішли пити каву."
        let expected = "Ми тестували Caravela, а потім пішли пити каву."
        var ns = [UInt64]()
        for i in 0..<2064 {
            let start = DispatchTime.now().uptimeNanoseconds
            let output = fixer.fix(input)
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            precondition(output == expected)
            if i >= 64 { ns.append(elapsed) }
        }
        ns.sort()
        print("TermFixer.fix, 2000 samples in microseconds")
        print("median", Double(ns[999] + ns[1000]) / 2000, "p95", Double(ns[1899]) / 1000)
    }
}

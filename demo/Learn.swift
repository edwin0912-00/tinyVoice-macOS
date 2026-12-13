import Foundation

@main enum Demo {
    static func main() {
        let english = "The first draft is ready, and I love the new cover."
        precondition(TermFixer(glossary: TermFixer.defaultGlossary).fix(english) == english)
        print(english)
        let first = "Ми презентували каравелу на виставці у Львові."
        let edit = "Ми презентували Caravela на виставці у Львові."
        let next = "Ми тестували каравелу, а потім пішли пити каву."
        var g = TermFixer.defaultGlossary
        let observations = PasteCorrectionLearner.diff(pasted:first, fixed:edit, aliases:g.aliases)
        precondition(observations == [.alias(source:"каравелу", replacement:"Caravela")])
        for case let .alias(source, spelling) in observations { g.aliases[source] = spelling }
        let fixed = TermFixer(glossary:g).fix(next)
        precondition(fixed == "Ми тестували Caravela, а потім пішли пити каву.")
        precondition(PasteCorrectionLearner.diff(pasted:"Дякую.",fixed:"Дякую!").isEmpty)
        print(first,edit,next,fixed,separator:"\n")
    }
}

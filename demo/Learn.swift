import Foundation

@main enum Demo {
    static func main() {
        let first = "Відкрий каравелу, перевір макет і напиши команді."
        let edit = "Відкрий Caravela, перевір макет і напиши команді."
        let next = "Відкрий каравелу, а потім збережи документ."
        var g = TermFixer.defaultGlossary
        let observations = PasteCorrectionLearner.diff(pasted:first, fixed:edit, aliases:g.aliases)
        precondition(observations == [.alias(source:"каравелу", replacement:"Caravela")])
        for case let .alias(source, spelling) in observations { g.aliases[source] = spelling }
        let fixed = TermFixer(glossary:g).fix(next)
        precondition(fixed == "Відкрий Caravela, а потім збережи документ.")
        precondition(PasteCorrectionLearner.diff(pasted:"Дякую.",fixed:"Дякую!").isEmpty)
        print(first,edit,next,fixed,separator:"\n")
    }
}

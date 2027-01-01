// Only compiled by the offline experiment. Parse Swift tokens, never match comments or strings.
import Foundation
import SwiftParser
import SwiftSyntax

struct Anchor: Encodable {
    let start: Int
    let end: Int
    let scope: [String]
}

let source = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
let file = Parser.parse(source: source)
guard !file.hasError else { exit(2) }
var rows: [Anchor] = []
for token in file.tokens(viewMode: .sourceAccurate) {
    var names: [String] = []
    var parent = token.parent
    while let node = parent {
        if let type = node.as(StructDeclSyntax.self) { names.append("struct " + type.name.text) }
        if let type = node.as(EnumDeclSyntax.self) { names.append("enum " + type.name.text) }
        if let type = node.as(ClassDeclSyntax.self) { names.append("class " + type.name.text) }
        if let fn = node.as(FunctionDeclSyntax.self) {
            names.append("func " + fn.name.text + fn.signature.parameterClause.trimmedDescription)
        }
        if let variable = node.as(PatternBindingSyntax.self) { names.append("var " + variable.pattern.trimmedDescription) }
        if node.is(StringLiteralExprSyntax.self) { names.append("string") }
        parent = node.parent
    }
    rows.append(Anchor(start: token.positionAfterSkippingLeadingTrivia.utf8Offset,
                       end: token.endPositionBeforeTrailingTrivia.utf8Offset, scope: names.reversed()))
}
FileHandle.standardOutput.write(try JSONEncoder().encode(rows))

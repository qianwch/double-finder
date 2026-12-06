import Foundation

/// All navigation uses original alignment rows, even when matching rows are hidden.
struct ComparisonDisplayRows {
    enum Filter: Int { case all, differences, context }

    let count: Int
    let differences: IndexSet
    let sectionStarts: [Int]

    init(_ rows: [DiffEngine.Row]) {
        count = rows.count
        differences = IndexSet(rows.indices.filter { rows[$0].isDifference })
        sectionStarts = differences.rangeView.map(\.lowerBound)
    }

    func visible(in filter: Filter) -> [Int] {
        switch filter {
        case .all: return Array(0..<count)
        case .differences: return Array(differences)
        case .context:
            var context = IndexSet()
            for run in differences.rangeView {
                context.insert(integersIn: max(0, run.lowerBound - 3)..<min(count, run.upperBound + 3))
            }
            return Array(context)
        }
    }
}

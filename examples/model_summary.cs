// Counts model elements per category in the active document.
//   rb.ps1 run examples\model_summary.cs

if (doc == null) return "No document open.";

var counts = new FilteredElementCollector(doc)
    .WhereElementIsNotElementType()
    .Where(e => e.Category != null)
    .GroupBy(e => e.Category.Name)
    .OrderByDescending(g => g.Count())
    .Take(15)
    .ToDictionary(g => g.Key, g => g.Count());

Console.WriteLine($"{doc.Title}: top {counts.Count} categories by element count");
return counts;

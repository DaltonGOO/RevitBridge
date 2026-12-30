// Edits the model in a transaction, to show that -Rollback leaves it untouched.
//   rb.ps1 run examples\rollback_demo.cs -Rollback
// Run it twice: "before" is the same both times, because the edit never sticks.

if (doc == null) return "No document open.";

var info = doc.ProjectInformation;
var before = info.Name;

using (var t = new Transaction(doc, "RevitBridge demo"))
{
    t.Start();
    info.Name = "Changed by RevitBridge";
    t.Commit();
}

return new { before, during = info.Name };

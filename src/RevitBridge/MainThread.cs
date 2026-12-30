using System;
using System.Collections.Concurrent;
using System.Threading.Tasks;
using Autodesk.Revit.UI;

namespace RevitBridge
{
    /// <summary>
    /// Marshals work from the HTTP threads onto Revit's main thread. The Revit API may only be
    /// called from a valid API context, which an ExternalEvent provides when Revit is idle.
    /// </summary>
    internal sealed class MainThread : IExternalEventHandler
    {
        private sealed class Job
        {
            public Job(Func<UIApplication, object?> work) { Work = work; }

            public readonly Func<UIApplication, object?> Work;
            public readonly TaskCompletionSource<object?> Completion =
                new TaskCompletionSource<object?>(TaskCreationOptions.RunContinuationsAsynchronously);
            public volatile bool Abandoned;
            public volatile bool Started;
        }

        private readonly ConcurrentQueue<Job> _queue = new ConcurrentQueue<Job>();
        private ExternalEvent? _event;

        public void Attach(ExternalEvent externalEvent) => _event = externalEvent;

        public async Task<object?> RunAsync(Func<UIApplication, object?> work, TimeSpan timeout)
        {
            if (_event == null) throw new InvalidOperationException("Bridge is not attached to Revit.");

            var job = new Job(work);
            _queue.Enqueue(job);
            _event.Raise();

            var finished = await Task.WhenAny(job.Completion.Task, Task.Delay(timeout)).ConfigureAwait(false);
            if (finished != job.Completion.Task)
            {
                // A job that has not started is dropped so it cannot run unexpectedly later.
                job.Abandoned = true;
                throw new TimeoutException(job.Started
                    ? $"The code is still running in Revit after {timeout.TotalSeconds:0}s. It was not cancelled; it may be waiting on a dialog."
                    : $"Revit did not become idle within {timeout.TotalSeconds:0}s. A modal dialog may be open or a command may be in progress. The request was dropped.");
            }

            return await job.Completion.Task.ConfigureAwait(false);
        }

        public void Execute(UIApplication app)
        {
            while (_queue.TryDequeue(out var job))
            {
                if (job.Abandoned) continue;
                job.Started = true;
                try { job.Completion.SetResult(job.Work(app)); }
                catch (Exception ex) { job.Completion.SetException(ex); }
            }
        }

        public string GetName() => "RevitBridge";
    }
}

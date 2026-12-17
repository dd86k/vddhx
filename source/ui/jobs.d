/// Background jobs per document: locks, progress, cancel.
module ui.jobs;

import ddlogger;
import search;
import worker : BackgroundWorker;
import ui;

package:

/// Whether a job is walking `d` (edits refused).
bool ui_busy(const(Document)* d)
{
    if (d.job && d.job.busy)
        return true;
    foreach (const(Document)* other; docs)
        if (other.jobPeer is d && other.job && other.job.busy)
            return true;
    return false;
}

/// Whether `v` is waiting on its document's job.
bool ui_locked(const(View)* v)
{
    return ui_busy(v.doc) && v.doc.jobView is v;
}

/// Refuse an edit or second job on a busy document, with a message.
/// Returns: true if refused.
bool ui_refuse_busy(const(Document)* d)
{
    if (ui_busy(d) == false)
        return false;
    // Busy as a diff peer means a search.
    JobKind kind = d.job && d.job.busy ? d.jobKind : JobKind.search;
    ui_status("busy %s %s, Esc cancels", JOB_VERBS[kind], ui_clip(d.title, 32));
    return true;
}

/// Ditto for edits, also refused on restricted documents.
bool ui_refuse_edit(const(Document)* d)
{
    if (ui_refuse_busy(d))
        return true;
    if (d.restricted == false)
        return false;
    ui_status("%s is read-only; turn off Edit > Read-Only", ui_clip(d.title, 32));
    return true;
}

/// Tab progress for `v`, -1 if none.
int ui_job_progress(const(View)* v)
{
    if (ui_locked(v) == false)
        return -1;
    return v.doc.job.progress;
}

/// Kind of background job, for its messages.
enum JobKind { search, hash, export_, align_ }
/// Ditto, as in "search canceled".
immutable string[] JOB_NOUNS = ["search", "hash", "export", "alignment"];
/// Ditto, as in "busy searching".
immutable string[] JOB_VERBS = ["searching", "hashing", "exporting", "aligning"];

/// Run `walk` on `v`'s document on a worker, then `land(v)` on the UI thread.
/// `v` is locked and edits refused until then, on `peer` too if the walk reads
/// it. Canceled, failed or orphaned walks don't land.
void ui_job(View* v, void delegate(ref SearchContext) walk, void delegate(View*) land,
    Document* peer = null, JobKind kind = JobKind.search)
{
    Document* d = v.doc;
    if (d.job is null)
        d.job = new BackgroundWorker;
    BackgroundWorker job = d.job;

    SearchContext* ctx = search_context(d.editor);
    ctx.cancel   = job.cancelToken();
    ctx.progress = (int percent) { job.reportProgress(percent); };

    job.doWork   = (BackgroundWorker) { walk(*ctx); };
    job.workDone = (bool canceled, Exception error) {
        d.jobView = null;
        d.jobPeer = null;
        if (error)
        {
            logError("%s failed: %s", JOB_NOUNS[kind], error.msg);
            ui_status("%s failed: %s", JOB_NOUNS[kind], ui_clip(error.msg, 44));
        }
        else if (canceled)
            ui_status("%s canceled", JOB_NOUNS[kind]);
        else if (v.doc is d)
            land(v);
    };
    d.jobView  = v;
    d.jobPeer  = peer !is d ? peer : null;
    d.jobKind  = kind;
    job.run();
}

/// Whether any job is running.
public bool ui_jobs_busy()
{
    foreach (const(Document)* d; docs)
        if (ui_busy(d))
            return true;
    return false;
}

/// Cancel the focused view's job.
/// Returns: false if none, so the key can do something else.
public bool ui_job_cancel()
{
    if (ui_locked(&focusedView()) == false)
        return false;
    focusedDoc.job.cancel();
    return true;
}

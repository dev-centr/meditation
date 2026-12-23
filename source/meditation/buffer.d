/// Copy-on-write file buffer: memory-mapped read-only open -> lazy PieceTable promotion.
module meditation.buffer;

import std.algorithm : max, min;
import std.file : exists, getSize, mkdirRecurse, readText, remove, rename, write;
import std.mmfile : MmFile;
import std.path : baseName, dirName;
import std.string : indexOf;
import text_engine.piece_table : LineCol, PieceTable;

enum LineEnding : ubyte
{
    lf,
    crlf,
}

/// Manages a document that opens instantly via `MmFile` (read-only mapping)
/// and promotes to `PieceTable` on the first mutating edit.
final class CoWBuffer
{
    string filePath;
    bool readOnlyPreview;
    bool dirty;
    LineEnding eol = LineEnding.lf;
    string encodingLabel = "UTF-8";

    private MmFile _mm;
    private string _rawView;       // slice of mmapped bytes OR initial string (never copied until edit)
    private bool _mapped;
    private bool _promoted;
    private PieceTable _pt;
    private size_t[] _lineStarts;
    private bool _linesIndexed;
    private ulong _version = 1;

    this(string initialText = "", bool preview = false) @trusted
    {
        readOnlyPreview = preview;
        _rawView = initialText;
        _mapped = false;
        _promoted = false;
        detectEol(initialText);
        buildLineIndex();
    }

    static CoWBuffer openFile(string path, bool preview = false) @trusted
    {
        auto b = new CoWBuffer("", preview);
        b.filePath = path;
        if (!exists(path))
        {
            b._rawView = "";
            b.buildLineIndex();
            return b;
        }
        const sz = getSize(path);
        if (sz == 0)
        {
            b._rawView = "";
            b.buildLineIndex();
            return b;
        }
        // Memory-map read-only for zero-copy instant display (Windows CreateFileMappingW PAGE_READONLY).
        try
        {
            auto mm = new MmFile(path, MmFile.Mode.read, 0, null);
            b._mm = mm;
            b._rawView = cast(string) mm[0 .. cast(size_t) sz];
            b._mapped = true;
        }
        catch (Exception)
        {
            // Fallback for virtual filesystems or non-mappable paths.
            b._rawView = readText(path);
            b._mapped = false;
        }
        b.detectEol(b._rawView.length > 16384 ? b._rawView[0 .. 16384] : b._rawView);
        b.buildLineIndex();
        return b;
    }

    void closeMapping() @trusted
    {
        if (_mm !is null)
        {
            try
                destroy(_mm);
            catch (Exception)
            {
            }
            _mm = null;
        }
        _mapped = false;
    }

    ulong contentVersion() const @safe @nogc pure nothrow
    {
        return _version;
    }

    bool isPromoted() const @safe @nogc pure nothrow
    {
        return _promoted;
    }

    bool isMapped() const @safe @nogc pure nothrow
    {
        return _mapped;
    }

    string displayName() const @safe
    {
        return filePath.length ? baseName(filePath) : "Untitled";
    }

    size_t byteLength() const @safe @nogc pure nothrow
    {
        return _promoted ? _pt.length : _rawView.length;
    }

    bool canUndo() const @safe @nogc pure nothrow
    {
        return _promoted && _pt.canUndo;
    }

    bool canRedo() const @safe @nogc pure nothrow
    {
        return _promoted && _pt.canRedo;
    }

    /// Promote read-only preview mode to writable editing immediately.
    void promoteToWritable() @safe @nogc nothrow
    {
        readOnlyPreview = false;
    }

    /// Materialize into `PieceTable` on first mutation (copy-on-write transition).
    void ensurePieceTable() @trusted
    {
        if (_promoted)
            return;
        string initial;
        if (_mapped)
        {
            // Copy bytes out once before unmapping so Windows won't lock the file during atomic save.
            initial = _rawView.idup;
            closeMapping();
        }
        else
        {
            initial = _rawView;
        }
        _pt = new PieceTable(initial);
        _rawView = null;
        _promoted = true;
    }

    size_t lineCount() @trusted
    {
        if (_promoted)
            return _pt.lineCount();
        if (!_linesIndexed)
            buildLineIndex();
        return _lineStarts.length ? _lineStarts.length : 1;
    }

    string lineText(size_t lineIdx) @trusted
    {
        if (_promoted)
            return _pt.lineText(lineIdx);
        if (!_linesIndexed)
            buildLineIndex();
        if (lineIdx >= _lineStarts.length)
            return "";
        const start = _lineStarts[lineIdx];
        size_t end = (lineIdx + 1 < _lineStarts.length) ? (_lineStarts[lineIdx + 1] - 1) : _rawView.length;
        if (end > start && _rawView[end - 1] == '\r')
            end--;
        return _rawView[start .. end];
    }

    string fullText() @trusted
    {
        if (_promoted)
            return _pt.text();
        return _rawView.idup;
    }

    string slice(size_t start, size_t end) @trusted
    {
        if (_promoted)
            return _pt.slice(start, end);
        if (start >= end || start >= _rawView.length)
            return "";
        return _rawView[start .. min(end, _rawView.length)];
    }

    LineCol lineColAt(size_t offset) @trusted
    {
        if (_promoted)
            return _pt.lineColAt(offset);
        if (!_linesIndexed)
            buildLineIndex();
        offset = min(offset, _rawView.length);
        size_t lo = 0;
        size_t hi = _lineStarts.length;
        while (lo + 1 < hi)
        {
            const mid = lo + (hi - lo) / 2;
            if (_lineStarts[mid] <= offset)
                lo = mid;
            else
                hi = mid;
        }
        return LineCol(lo, offset - _lineStarts[lo]);
    }

    size_t offsetAt(size_t line, size_t col) @trusted
    {
        if (_promoted)
            return _pt.offsetAt(line, col);
        if (!_linesIndexed)
            buildLineIndex();
        if (!_lineStarts.length)
            return 0;
        line = min(line, _lineStarts.length - 1);
        const start = _lineStarts[line];
        const nextStart = (line + 1 < _lineStarts.length) ? (_lineStarts[line + 1] - 1) : _rawView.length;
        size_t lineEnd = nextStart;
        if (lineEnd > start && lineEnd <= _rawView.length && _rawView[lineEnd - 1] == '\r')
            lineEnd--;
        return min(start + col, lineEnd);
    }

    bool insert(size_t offset, string text) @trusted
    {
        if (readOnlyPreview || !text.length)
            return false;
        ensurePieceTable();
        _pt.insert(offset, text, true);
        dirty = true;
        _version++;
        return true;
    }

    bool remove(size_t offset, size_t len) @trusted
    {
        if (readOnlyPreview || !len)
            return false;
        ensurePieceTable();
        _pt.remove(offset, len, true);
        dirty = true;
        _version++;
        return true;
    }

    bool replace(size_t offset, size_t len, string replacement) @trusted
    {
        if (readOnlyPreview)
            return false;
        ensurePieceTable();
        _pt.replace(offset, len, replacement, true);
        dirty = true;
        _version++;
        return true;
    }

    bool undo() @trusted
    {
        if (readOnlyPreview || !_promoted)
            return false;
        if (!_pt.undo())
            return false;
        dirty = true;
        _version++;
        return true;
    }

    bool redo() @trusted
    {
        if (readOnlyPreview || !_promoted)
            return false;
        if (!_pt.redo())
            return false;
        dirty = true;
        _version++;
        return true;
    }

    /// Atomic save via sibling temp file + rename/MoveFileExW.
    bool save(string targetPath = null, out string error) @trusted
    {
        const path = targetPath.length ? targetPath : filePath;
        if (!path.length)
        {
            error = "No file path specified.";
            return false;
        }
        try
        {
            // Release read-only mmap if saving over the same file.
            if (_mapped)
                ensurePieceTable();
            const content = fullText();
            const parent = dirName(path);
            if (parent.length && !exists(parent))
                mkdirRecurse(parent);
            const tmpPath = path ~ ".meditation.tmp";
            write(tmpPath, content);
            version (Windows)
            {
                import core.sys.windows.windows : MoveFileExW, MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH;
                import std.utf : toUTF16z;

                if (!MoveFileExW(tmpPath.toUTF16z, path.toUTF16z, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
                {
                    import std.file : rmFile = remove;
                    if (exists(path))
                        rmFile(path);
                    rename(tmpPath, path);
                }
            }
            else
            {
                rename(tmpPath, path);
            }
            filePath = path;
            dirty = false;
            return true;
        }
        catch (Exception ex)
        {
            error = ex.msg;
            return false;
        }
    }

    /// Simple case-insensitive forward search returning byte offset or `size_t.max`.
    size_t findNext(string needle, size_t fromOffset, bool caseSensitive = false) @trusted
    {
        if (!needle.length)
            return size_t.max;
        const hay = fullText();
        if (fromOffset >= hay.length)
            fromOffset = 0;
        ptrdiff_t idx;
        if (caseSensitive)
            idx = indexOf(hay[fromOffset .. $], needle);
        else
            idx = indexOf(hay[fromOffset .. $], needle, CaseSensitive.no);
        if (idx >= 0)
            return fromOffset + cast(size_t) idx;
        if (fromOffset > 0)
        {
            if (caseSensitive)
                idx = indexOf(hay[0 .. fromOffset], needle);
            else
                idx = indexOf(hay[0 .. fromOffset], needle, CaseSensitive.no);
            if (idx >= 0)
                return cast(size_t) idx;
        }
        return size_t.max;
    }

    private enum CaseSensitive
    {
        no = 0,
        yes = 1,
    }

    private void detectEol(const(char)[] sample) @safe @nogc pure nothrow
    {
        foreach (i, c; sample)
        {
            if (c == '\n')
            {
                eol = (i > 0 && sample[i - 1] == '\r') ? LineEnding.crlf : LineEnding.lf;
                return;
            }
        }
        eol = LineEnding.lf;
    }

    private void buildLineIndex() @safe nothrow
    {
        _lineStarts.length = 0;
        _lineStarts ~= 0;
        foreach (i, c; _rawView)
        {
            if (c == '\n')
                _lineStarts ~= i + 1;
        }
        _linesIndexed = true;
    }
}

unittest
{
    auto b = new CoWBuffer("hello\nworld\n", true);
    assert(b.readOnlyPreview);
    assert(!b.isPromoted);
    assert(b.lineCount() == 3);
    assert(b.lineText(0) == "hello");
    assert(b.lineText(1) == "world");
    // Preview mode rejects mutations until promoted.
    assert(!b.insert(5, "!"));
    b.promoteToWritable();
    assert(b.insert(5, "!"));
    assert(b.isPromoted);
    assert(b.dirty);
    assert(b.lineText(0) == "hello!");
    assert(b.undo());
    assert(b.lineText(0) == "hello");
    assert(b.redo());
    assert(b.lineText(0) == "hello!");
}

unittest
{
    import std.path : buildPath;
    import std.file : tempDir, remove, write;
    const p = buildPath(tempDir(), "meditation_cow_test.txt");
    scope (exit) if (exists(p)) remove(p);
    write(p, "alpha\r\nbeta\r\ngamma");
    auto b = CoWBuffer.openFile(p, false);
    assert(b.eol == LineEnding.crlf);
    assert(b.lineCount() == 3);
    assert(b.lineText(1) == "beta");
    b.insert(b.offsetAt(1, 4), "_2");
    string err;
    assert(b.save(null, err), err);
    assert(!b.dirty);
    auto b2 = CoWBuffer.openFile(p, true);
    assert(b2.lineText(1) == "beta_2");
    b2.closeMapping();
}

module hoster.main;

import std.compiler : version_major, version_minor;
import std.datetime.systime : Clock;
import std.format;
import std.functional : toDelegate;
import std.stdio;
import std.getopt;
import std.string : toLower, stripRight;
import utils : collectPeriodically;
import motoori, database, sitemap, api;
import extra.windows;
import extra.bugcodes;

import ddhttpd;

static import std.file;
alias readAll = std.file.read;

private:

// Public resources are served from fixed URLs without a cache-busting suffix,
// so the window has to stay short enough for an update to be picked up.
enum string PUB_CACHE_CONTROL = "public, max-age=3600";

/// Serve a public resource, under GET and HEAD.
///
/// Release builds read the file once, at startup, and hand the server a persistent
/// pointer to it. Debug builds re-read it per request, so editing a stylesheet
/// or a script only needs a refresh; the reply has to be copied there, as the
/// bytes are GC-owned and would otherwise be collected under the server.
HTTPServer addPubRoute(HTTPServer http, string path, const(char)[] contentType)
{
    debug
        string source = "pub"~path;
    else
        ubyte[] buffer = cast(ubyte[])readAll( "pub"~path );

    RequestHandler handler = (ref HTTPRequest req)
    {
        debug
        {
            req.addHeader("Cache-Control", "no-store");
            try
                req.reply(200, HTTPReply.copyBuffer( readAll(source) ), contentType);
            catch (Exception ex) // Mid-edit file, or one that just got removed
                req.reply(500, HTTPReply.copyBuffer(ex.msg), "text/plain");
        }
        else
        {
            req.addHeader("Cache-Control", PUB_CACHE_CONTROL);
            req.reply(200, HTTPReply.staticBuffer(buffer), contentType);
        }
    };

    return http
        .addRoute("GET", path, handler)
        .addRoute("HEAD", path, handler);
}

// Weak, since /search prints its own timing. Null until startup sets it,
// and always null in debug builds, which re-read pub/ per request.
__gshared string site_etag;

/// Make the entity tag for a server started at stdTime.
string makeETag(long stdTime)
{
    return format(`W/"%x"`, stdTime);
}

/// True if an If-None-Match header lists etag, weak or strong.
bool matchETag(const(char)[] header, const(char)[] etag)
{
    import std.algorithm.searching : canFind;

    // The quotes cannot appear inside a tag, so this only matches a whole one
    return etag.length > 2 && header.canFind(etag[2..$]);
}
unittest
{
    string etag = makeETag(0xabc);
    assert(etag == `W/"abc"`);
    assert(matchETag(`W/"abc"`, etag));
    assert(matchETag(`"abc"`, etag));
    assert(matchETag(`"1", W/"abc", "2"`, etag));
    assert(matchETag(`W/"abcd"`, etag) == false);
    assert(matchETag(`W/"0abc"`, etag) == false);
    assert(matchETag(`abc`, etag) == false);
    assert(matchETag(null, etag) == false);
    assert(matchETag(`W/"abc"`, null) == false);
}

/// Tag GET and HEAD replies, answering 304 when the client has the current one.
bool checkETag(ref HTTPRequest req)
{
    if (site_etag is null || (req.method != "GET" && req.method != "HEAD"))
        return true;

    req.addHeader("ETag", site_etag);
    if (matchETag(req.header("If-None-Match"), site_etag) == false)
        return true;

    req.reply(304, HTTPReply.staticBuffer(""), null);
    collectPeriodically();
    return false;
}

// Operator-supplied markup for the About page, from --about-file. It comes
// from the file the deployment points at, not from a request, so it is written
// out verbatim.
__gshared string about_file;
__gshared string about_extra;

/// Load --about-file, once at startup.
///
/// Release builds keep the bytes; debug builds read and discard them, so a bad
/// path still fails at startup while aboutExtra() re-reads per request.
void loadAboutFile(string path)
{
    ubyte[] content = cast(ubyte[])readAll(path);
    about_file = path;
    debug {} else about_extra = cast(string)content;
}

const(char)[] aboutExtra()
{
    debug
    {
        if (about_file is null)
            return null;
        try
            return cast(const(char)[])readAll(about_file);
        catch (Exception ex) // Mid-edit file, or one that just got removed
            return null;
    }
    else return about_extra;
}

/// Serve robots.txt, which unlike the rest of pub/ cannot be handed over
/// verbatim: the Sitemap directive it carries has to be an absolute URL, and
/// the origin is only known per request while --base-url is unset.
HTTPServer addRobotsRoute(HTTPServer http)
{
    string content = cast(string)readAll("pub/robots.txt");

    return http.addRoute("GET", "/robots.txt", (ref HTTPRequest req)
    {
        HTTPReply buffer = HTTPReply.create(content.length + 128);
        buffer.put(content);
        if (content.length && content[$-1] != '\n')
            buffer.put("\n");

        char[300] originbuf = void;
        const(char)[] origin = requestOrigin(req, originbuf);
        if (origin.length)
            buffer.writef("Sitemap: %s/sitemap.xml\n", origin);

        req.addHeader("Cache-Control", PUB_CACHE_CONTROL);
        req.reply(200, buffer, "text/plain");
    });
}

// temporary until moved to database
import std.algorithm.sorting : sort;
struct ErrorModule
{
    const(char)[] name;
    const(char)[] message;
    const(char)[] symbolic;
}

// A reply that outgrows its buffer is realloc'd and copied, and the listing
// pages run into the megabytes, so they size themselves off the text they are
// about to write. These cover what surrounds that text.

/// The cells and links around one row's text.
enum ROW_MARKUP = 128;
/// Header, prose, and footer around a table.
enum PAGE_MARKUP = 8 * 1024;
/// One release tag, as putReleaseTag writes it.
enum RELEASE_TAG_MARKUP = 80;

/// Budget for a "Found in" cell, which carries up to one tag per release.
size_t releaseTagsMarkup()
{
    return databaseWindowsReleases().length * RELEASE_TAG_MARKUP;
}

// Inlined in <head> and deliberately not in theme.js: the theme class has to
// land before the first paint, and theme.js only runs at the end of <body>.
// The class goes on <html> because <body> does not exist yet at this point.
immutable string THEME_BOOTSTRAP = `<script>`~
    `function applyTheme(t){`~
        `var c=document.documentElement.classList;`~
        `c.remove('light','dark','highcontrast');`~
        `c.add(t);`~
        `try{localStorage.setItem('theme',t)}catch(e){}`~
    `}`~
    `(function(){`~
        `var t=null;`~
        `try{t=localStorage.getItem('theme')}catch(e){}`~
        `if(!t)t=window.matchMedia&&window.matchMedia('(prefers-color-scheme: light)').matches?'light':'dark';`~
        `applyTheme(t)`~
    `})()`~
    `</script>`;

// Expansions for the abbreviations that turn up in prose. Written once here
// rather than at each use: the two hand-written API expansions had already
// drifted apart, and one of them was spelled `tittle` and so expanded nothing.
// The error-code type names (Win32, HRESULT, NTSTATUS, LSTATUS) are deliberately
// absent — they are names rather than contractions, and /windows/error-types
// defines each one at length. DLL and MUI are absent for the opposite reason:
// /windows/modules spells both out in prose, which explains more than a tooltip.
enum ABBR_API   = `<abbr title="Application Programming Interface">API</abbr>`;
enum ABBR_COM   = `<abbr title="Component Object Model">COM</abbr>`;
enum ABBR_JSON  = `<abbr title="JavaScript Object Notation">JSON</abbr>`;
enum ABBR_MSVC  = `<abbr title="Microsoft Visual C++">MSVC</abbr>`;
enum ABBR_OEDB  = `<abbr title="Online Error Database">OEDB</abbr>`;
enum ABBR_SDK   = `<abbr title="Software Development Kit">SDK</abbr>`;
enum ABBR_URL   = `<abbr title="Uniform Resource Locator">URL</abbr>`;
enum ABBR_WOW64 = `<abbr title="Windows 32-bit on Windows 64-bit">SysWOW64</abbr>`;

void prepareHeader(ref HTTPReply buffer, ref HTTPRequest req, string title,
    const(char)[] description, string canonical, ActiveTab tab, string search_query = null,
    bool noindex = false)
{
    // NOTE: Could have done a Pug/Diet template converter (by line) but lazy
    buffer.put(`<!DOCTYPE html>`);
    buffer.put(`<html lang="en">`);
    buffer.put(`<head>`);
    buffer.put(`<meta charset="utf-8">`);
    buffer.put(`<meta name="viewport" content="width=device-width, initial-scale=1">`);
    buffer.put(`<meta name="color-scheme" content="dark light">`);
    if (noindex)
        buffer.put(`<meta name="robots" content="noindex">`);
    buffer.put(`<meta property="og:site_name" content="OEDB">`);
    buffer.put(`<meta property="og:type" content="website">`);
    buffer.writef(`<meta property="og:title" content="%s">`, title);
    if (description.length)
    {
        buffer.put(`<meta name="description" content="`);
        putSummary(buffer, description);
        buffer.put(`">`);
        buffer.put(`<meta property="og:description" content="`);
        putSummary(buffer, description);
        buffer.put(`">`);
    }
    // Error pages pass no canonical: they have no one URL worth pointing at.
    if (canonical.length)
    {
        char[300] originbuf = void;
        const(char)[] origin = requestOrigin(req, originbuf);
        if (origin.length)
        {
            buffer.writef(`<link rel="canonical" href="%s%s">`, origin, canonical);
            buffer.writef(`<meta property="og:url" content="%s%s">`, origin, canonical);
        }
    }
    buffer.put(`<link rel="stylesheet" href="/chota.min.css">`);
    buffer.put(`<link rel="stylesheet" href="/main.css">`);
    buffer.put(`<link rel="icon" href="/favicon.png">`);
    buffer.writef(`<title>%s</title>`, title);
    buffer.put(THEME_BOOTSTRAP);
    buffer.put(`</head>`);
    
    buffer.put(`<body>`);
    
    // Offscreen until focused: the nav repeats on every page, so the keyboard
    // needs a way past it.
    buffer.put(`<a class="skip-link" href="#main">Skip to content</a>`);
    
    // navigation stuff (class.nav for Chota)
    buffer.put(`<nav class="nav">`);
    buffer.put(`<ul class="nav-left">`); // left nav
    buffer.put(`<li class="brand"><a href="/">`~ABBR_OEDB~`</a></li>`);
    if (tab == ActiveTab.windows)
        buffer.put(`<li class="tabs"><a href="/windows/" class="active">Windows</a></li>`);
    else
        buffer.put(`<li class="tabs"><a href="/windows/">Windows</a></li>`);
    if (tab == ActiveTab.crt)
        buffer.put(`<li class="tabs"><a href="/crt/" class="active">C Runtimes</a></li>`);
    else
        buffer.put(`<li class="tabs"><a href="/crt/">C Runtimes</a></li>`);
    if (tab == ActiveTab.api)
        buffer.put(`<li class="tabs"><a href="/api" class="active">API</a></li>`);
    else
        buffer.put(`<li class="tabs"><a href="/api">API</a></li>`);
    if (tab == ActiveTab.about)
        buffer.put(`<li class="tabs"><a href="/about" class="active">About</a></li>`);
    else
        buffer.put(`<li class="tabs"><a href="/about">About</a></li>`);
    buffer.put(`</ul>`); // left nav
    buffer.put(`<ul class="nav-right">`); // right nav
    buffer.put(`<li class="theme-switch">`);
    buffer.put(`<button onclick="toggleThemeMenu()" class="button hidden icon-only i i-sun" id="theme-button" aria-label="Theme" aria-haspopup="true" aria-expanded="false" aria-controls="theme-menu"></button>`);
    buffer.put(`<ul class="hidden" id="theme-menu">`); // theme menu
    buffer.put(`<li><button onclick="applyThemeLight()" class="button">Light</button></li>`);
    buffer.put(`<li><button onclick="applyThemeDark()" class="button">Dark</button></li>`);
    buffer.put(`<li><button onclick="applyThemeHighConstrast()" class="button">High contrast</button></li>`);
    buffer.put(`</ul>`); // theme menu
    buffer.put(`</li>`);
    buffer.put(`<li>`);
    buffer.put(`<form action="/search" role="search">`); // search
    // A placeholder is not a label: it goes away as soon as the field has a value.
    buffer.put(`<label class="visually-hidden" for="search-input">Search</label>`);
    buffer.put(`<input name="q" id="search-input" placeholder="Search"`);
    if (search_query) buffer.writef(` value="%s"`, search_query);
    buffer.put(` />`);
    // A button, not an input: only a real element carries the ::before the icon rides on
    buffer.put(`<button type="submit" class="button icon-only i i-search" aria-label="Search"></button>`);
    buffer.put(`</form>`); // search
    buffer.put(`</li>`);
    buffer.put(`</ul>`); // right nav
    buffer.put(`</nav>`);
    
    buffer.put(`<main id="main" class="content">`);
}
// Row count past which a table stops being scannable by eye.
enum FILTER_MIN_ROWS = 25;

// Filter box for tables too long to scan by eye. Hidden until table.js reveals
// it, since it does nothing without scripting — which is also why the field is
// named by aria-label: a <label> element would have to be toggled in step.
void putTableFilter(ref HTTPReply buffer, string table_id, string placeholder)
{
    buffer.writef(`<input type="text" class="table-filter hidden" data-table="%s" placeholder="%s" aria-label="%s" />`,
        table_id, placeholder, placeholder);
}
// Counter card on the front page. A null link leaves the label as plain text.
void putStatCard(ref HTTPReply buffer, size_t count, string label, string link = null)
{
    buffer.writef(`<div class="col card stat"><span class="stat-value">%d</span>`, count);
    if (link)
        buffer.writef(`<a class="stat-label" href="%s">%s</a>`, link, label);
    else
        buffer.writef(`<span class="stat-label">%s</span>`, label);
    buffer.put(`</div>`);
}
struct SectionLink
{
    string url;
    string label;
}
// Front page card introducing one section of the site and its pages
void putSectionCard(ref HTTPReply buffer, string title, string url,
    const(char)[] description, SectionLink[] links)
{
    buffer.writef(`<div class="col card section"><h2><a href="%s">%s</a></h2>`, url, title);
    buffer.writef(`<p>%s</p>`, description);
    buffer.put(`<ul>`);
    foreach (ref SectionLink link; links)
        buffer.writef(`<li><a href="%s">%s</a></li>`, link.url, link.label);
    buffer.put(`</ul></div>`);
}
// Field reference tables on the API page
enum FIELD_TABLE_HEAD = `<table class="table">`~
    `<thead><tr><th>Field</th><th>Type</th><th>Values</th></tr></thead><tbody>`;
enum FIELD_TABLE_FOOT = `</tbody></table>`;

void putFieldRow(ref HTTPReply buffer, string name, string type, string values)
{
    buffer.writef(`<tr><td><code>%s</code></td><td>%s</td><td>%s</td></tr>`, name, type, values);
}
void prepareFooter(ref HTTPReply buffer, bool tablejs = false)
{
    buffer.put(`</main>`);
    
    // footer
    buffer.put(`<footer>`);
    buffer.put(`<div>`);
    buffer.put(`<span>Made by <a href="https://github.com/dd86k" target="_blank" rel="noopener">dd86k`~
        `<span class="visually-hidden"> (opens in a new tab)</span></a></span>`);
    buffer.put(`<span class="right">Written in <a href="https://dlang.org">D (Dlang)</a></span>`);
    buffer.put(`</div>`);
    buffer.put(`<div>`);
    buffer.put(`<span>No rights reserved</span>`);
    buffer.put(`<span class="right">Built: Motoori `~PROJECT_VERSION~` (`~__TIMESTAMP__~`)</span>`);
    buffer.put(`</div>`);
    buffer.put(`</footer>`);
    
    buffer.put(`<script src="/theme.js"></script>`);
    buffer.put(`<script src="/search.js"></script>`);
    if (tablejs)
        buffer.put(`<script src="/table.js"></script>`);
    
    buffer.put(`</body>`);
    buffer.put(`</html>`);
}
// Windows changed its logo twice across the releases covered here: the Aero
// flag up to 7, the flat tilted flag from 8 to 10, and the straight panes of 11.
// The build string is the only version data a release carries.
string releaseIconClass(string build)
{
    import std.array : split;
    import std.conv : to;

    string[] parts = split(build, '.');
    if (parts.length < 3)
        return "win-flat";

    try
    {
        uint major  = to!uint(parts[0]);
        uint minor  = to!uint(parts[1]);
        uint number = to!uint(parts[2]);

        if (major < 6 || (major == 6 && minor <= 1))
            return "win-aero";
        if (major >= 10 && number >= 22000)
            return "win-modern";
    }
    catch (Exception) // hand-edited metadata shouldn't change the page
    {
    }

    return "win-flat";
}
void putReleaseTag(ref HTTPReply buffer, ref WindowsRelease release)
{
    buffer.writef(`<span class="tag is-small %s" title="%s">%s</span>`,
        releaseIconClass(release.build), release.name, release.key);
}
// Write the OS releases an entry was found in, as tags
void putWindowsOS(ref HTTPReply buffer, WindowsOSSet os)
{
    foreach (ref WindowsRelease release; databaseWindowsReleases())
    {
        if ((os & release.bit) == 0)
            continue;

        putReleaseTag(buffer, release);
    }
}
// Read a code under both layouts. The bit tables mirror the ones on
// /windows/error-types, so a reader can compare the documented layout with a
// value filled into it.
void putWindowsCodeDecoding(ref HTTPReply buffer, uint code)
{
    buffer.put(`<strong>As HRESULT:</strong>`);
    putHResultDecoding(buffer, code);

    buffer.put(`<strong>As NTSTATUS:</strong>`);
    putNtstatusDecoding(buffer, code);
}
void putHResultDecoding(ref HTTPReply buffer, uint code)
{
    HResultLayout layout = hresultLayout(code);
    WindowsFacility facility = hresultFacilityById(layout.facility);

    buffer.put(`<ul>`);
    buffer.writef(`<li>S: %d (%s)</li>`,
        layout.severity, layout.severity ? "Failure" : "Success");
    if (layout.reserved)
        buffer.writef(`<li>R: 1 (%s)</li>`, layout.ntstatus ?
            "Part of the wrapped NTSTATUS severity, since N is set" :
            "Reserved, must be clear in a well-formed HRESULT");
    buffer.writef(`<li>C: %d (%s)</li>`,
        layout.customer, layout.customer ? "Customer-defined" : "Microsoft-defined");
    buffer.writef(`<li>N: %d (%s)</li>`,
        layout.ntstatus, layout.ntstatus ? "Wraps an NTSTATUS value" : "Not an NTSTATUS value");
    if (layout.reservedX)
        buffer.put(`<li>X: 1 (Reserved, only expected on the TRK exceptions)</li>`);
    putFacilityItem(buffer, layout.facility, facility);
    buffer.writef(`<li>Code: 0x%04x (%d)</li>`, layout.code, layout.code);
    buffer.put(`</ul>`);
}
void putFacilityItem(ref HTTPReply buffer, ushort id, ref WindowsFacility facility)
{
    buffer.writef(`<li>Facility: 0x%03x (`, id);
    if (facility.name)
        buffer.writef(`%s: %s`, facility.name, facility.description);
    else if (id == 0) // NTSTATUS has no name for it, unlike FACILITY_NULL
        buffer.put(`Default`);
    else
        buffer.put(`Unknown facility`);
    buffer.put(`)</li>`);
}
void putNtstatusDecoding(ref HTTPReply buffer, uint code)
{
    NtstatusLayout layout = ntstatusLayout(code);
    WindowsFacility facility = ntstatusFacilityById(layout.facility);

    buffer.put(`<ul>`);
    buffer.writef(`<li>Sev: %d (%s)</li>`,
        layout.severity, ntstatusSeverityName(layout.severity));
    buffer.writef(`<li>C: %d (%s)</li>`,
        layout.customer, layout.customer ? "Customer-defined" : "Microsoft-defined");
    if (layout.reserved)
        buffer.put(`<li>N: 1 (Reserved, must be clear in a well-formed NTSTATUS)</li>`);
    putFacilityItem(buffer, layout.facility, facility);
    buffer.writef(`<li>Code: 0x%04x (%d)</li>`, layout.code, layout.code);
    buffer.put(`</ul>`);
}
//
// Documentation articles
//

// Written into the symbolic page, under whatever the headers and modules had to
// say about the same name. The body is put out verbatim: it was rendered by the
// extractor, off a source tree, not off anything a request carries.
void putWindowsDoc(ref HTTPReply buffer, ref WindowsDoc doc)
{
    if (doc.parameters.length)
    {
        buffer.put(`<h2>Parameters</h2>`);
        buffer.put(`<table class="table">`);
        buffer.put(`<thead><tr><th>Parameter</th><th>Description</th></tr></thead>`);
        buffer.put(`<tbody>`);
        foreach (ref WindowsDocParameter param; doc.parameters)
            buffer.writef(`<tr><td>%s</td><td>%s</td></tr>`, param.name, param.description);
        buffer.put(`</tbody></table>`);
    }

    // The article opens on prose with no heading of its own, and the sections
    // under it are <h2> like everything else on the page, so it needs one
    buffer.put(`<h2>Description</h2>`);
    buffer.put(`<div class="doc">`);
    buffer.put(doc.html);
    buffer.put(`</div>`);

    putDocSource(buffer, doc.url, "Windows driver documentation");
}

// Credit line for text taken out of a Microsoft documentation repository, which
// the licence asks for.
void putDocSource(ref HTTPReply buffer, string url, string corpus)
{
    buffer.writef(
        `<p class="doc-source">`~
        `Article text from the <a href="%s" target="_blank" rel="noopener">%s`~
        `<span class="visually-hidden"> (opens in a new tab)</span></a>, `~
        `by Microsoft, under the `~
        `<a href="https://creativecommons.org/licenses/by/4.0/" target="_blank" rel="noopener">CC BY 4.0`~
        `<span class="visually-hidden"> (opens in a new tab)</span></a> licence.`~
        `</p>`,
        url, corpus
    );
}

// A listing can name a header the dataset never covered, and the name is worth
// showing either way, just not as a link to a page that is not there.
void putHeaderRef(ref HTTPReply buffer, string header)
{
    if (databaseWindowsHeader(header).name.length)
        buffer.writef(`<a href="/windows/header/%s">%s</a>`, header, header);
    else
        buffer.put(header);
}

// What the Win32 documentation says about a name, written under whatever the
// headers and modules had to say about it. A name can be listed by more than one
// article, and where it is, the listings rarely word it the same way.
void putWin32Entries(ref HTTPReply buffer, Win32Result[] found)
{
    if (found.length == 0)
        return;

    buffer.put(`<h2>Documented in Win32</h2>`);
    foreach (ref Win32Result result; found)
    {
        buffer.writef(`<p><a href="/windows/win32/%s">%s</a>`,
            result.doc.key, result.doc.title);
        if (result.doc.header.length)
            buffer.writef(` (%s)`, result.doc.header);

        // Only worth printing where it adds something: the page already leads
        // with the code the header gives, and a few articles disagree with it.
        if (result.entry.origId.length)
            buffer.writef(`: %s`, result.entry.origId);
        buffer.put(`</p>`);

        if (result.entry.description.length)
        {
            buffer.put(`<p>`);
            putText(buffer, result.entry.description);
            buffer.put(`</p>`);
        }
    }
}

// A symbolic page for a name only the Win32 documentation carries: the listing
// entry is all there is, so it stands in for the header and message parts.
void pageWin32Symbol(ref HTTPReply buffer, Win32Result[] found)
{
    Win32Entry entry = found[0].entry;

    buffer.writef(
        `<p class="breadcrumb">`~
        `<a href="/windows/">Windows</a> / `~
        `<a href="/windows/win32">Win32</a> / `~
        `%s</p>`~
        `<h1>%s</h1>`,
        entry.name, entry.name
    );

    if (entry.origId.length)
    {
        char[32] codebuf = void;
        buffer.writef(`<p>Code: <a href="/windows/code/%s">%s</a> (%s)</p>`,
            sformatWindowsCodeURL(codebuf, entry.id), entry.origId, entry.decId);
        putWindowsCodeDecoding(buffer, entry.id);
    }
    else
    {
        // Return values and hit test results are documented without one, and a
        // page that stayed silent about it would read as though the code were
        // missing from the database instead.
        buffer.put(`<p>The documentation lists this name without a value.</p>`);
    }

    putWin32Entries(buffer, found);
}

/// One row of the bug code listing
struct BugCodeRow
{
    string name;
    string key;
    uint id;
    const(char)[] abstract_; /// Article summary, or the header message
    BugCodeCategory category;
    bool livedump;
}

// Every symbolic bugcodes.h defines, plus the bug checks documented since the
// header data was taken. Both halves are needed: the header has codes with no
// article, the documentation has articles for codes the header never got.
BugCodeRow[] bugCodeRows()
{
    WindowsHeader winheader = databaseWindowsHeader("bugcodes.h");

    BugCodeRow[] rows;
    rows.reserve(winheader.symbolics.length + 64);

    foreach (ref WindowsSymbolic sym; winheader.symbolics)
    {
        WindowsDoc doc = databaseWindowsDocByName(sym.key);
        rows ~= BugCodeRow(sym.name, sym.key, sym.id,
            doc.description.length ? doc.description : sym.message,
            bugcodeCategory(sym.name), bugcodeLiveDump(sym.name));
    }

    foreach (ref WindowsDoc doc; databaseWindowsDocs())
    {
        if (doc.kind != "bugcheck" || doc.header == "bugcodes.h")
            continue;

        rows ~= BugCodeRow(doc.name, doc.key, doc.id, doc.description,
            bugcodeCategory(doc.name), bugcodeLiveDump(doc.name));
    }

    sort!("a.id < b.id")(rows);
    return rows;
}

// A symbolic page for a name no header defines: every Device Manager problem
// code, and the bug checks added since the header data was taken. The article
// is all such an entry has, so it stands in for the header and message parts.
void pageWindowsDocSymbol(ref HTTPReply buffer, ref WindowsDoc doc)
{
    buffer.writef(
        `<p class="breadcrumb"><a href="/windows/">Windows</a> / %s</p>`~
        `<h1>%s</h1>`,
        doc.name, doc.name
    );

    // A problem code is an ordinal of the Device Manager rather than an error
    // code, so it gets neither a code page nor the layout decoding
    if (doc.kind == "cmprob")
    {
        buffer.writef(`<p>Device Manager problem code: %s</p>`, doc.decId);
    }
    else
    {
        char[32] codebuf = void;
        char[32] urlbuf = void;
        buffer.writef(`<p>Bug check code: <a href="/windows/code/%s">%s</a> (%s)</p>`,
            sformatWindowsCodeURL(urlbuf, doc.id),
            sformatWindowsCodeURL(codebuf, doc.id),
            doc.decId);
        putWindowsCodeDecoding(buffer, doc.id);
    }

    putWindowsDoc(buffer, doc);
}

const(char)[] crtDescription(char[] buffer, ref DatabaseCrt crt)
{
    return sformat(buffer, "Error codes and messages from the %s C runtime (%s).", crt.full, crt.arch);
}
void pageCrt(ref HTTPReply buffer, ref DatabaseCrt crt)
{
    buffer.writef(`<p class="breadcrumb"><a href="/crt/">C Runtimes</a> / %s</p>`, crt.name);
    buffer.writef(`<h1>%s</h1>`, crt.full);
    buffer.writef(`<p>Architecture: %s</p>`, crt.arch);
    
    putTableFilter(buffer, "messages", "Filter messages");
    buffer.put(
        `<table class="table" id="messages">`~
        `<thead>`~
            `<tr><th>Code</th><th style="width:80%">Message</th></tr>`~
        `</thead>`~
        `<tbody>`
    );

    size_t count;
    foreach (e; crt.messages)
    {
        ++count;
        buffer.writef(
            `<tr><td id="%s">%s</td><td>%s</td></tr>`,
            e.origId, e.code, e.message
        );
    }

    buffer.put(`</tbody>`);
    buffer.writef(`<tfoot><tr><td colspan="2">%s %s</td></tr></tfoot>`,
        count,
        plural(count,"entry","entries"));
    buffer.put(`</table>`);
}

/// Canonical page for a search query that can only mean one thing, null otherwise.
///
/// A code query never matches message text anyway, and its page decodes the
/// value even when nothing in the database carries it, so it always wins over
/// a result list. A name that exists verbatim wins for the same reason: the
/// search finds it too, but buried under everything it is a substring of.
string searchExactURL(char[] buffer, string query)
{
    uint code = void;
    if (parseCode(query, code))
        return cast(string)sformat(buffer, "/windows/code/0x%08x", code);

    WindowsHeader winheader = void;
    WindowsSymbolic winsymbol = databaseWindowsSymbolicByName(query, winheader);
    if (winsymbol.key.length)
        return cast(string)sformat(buffer, "/windows/error/%s", winsymbol.key);

    // Problem codes have no header defining them, only an article
    WindowsDoc windoc = databaseWindowsDocByName(query);
    if (windoc.key.length)
        return cast(string)sformat(buffer, "/windows/error/%s", windoc.key);

    Win32Result[] win32 = databaseWin32ByName(query);
    if (win32.length)
        return cast(string)sformat(buffer, "/windows/error/%s", win32[0].entry.key);

    return null;
}

//
// CLI
//

static immutable string PAGE_VERSION =
`motoori `~PROJECT_VERSION~` (built: `~__TIMESTAMP__~`)
No rights resersved
License : CC0-1.0
Homepage: https://github.com/dd86k/motoori
Compiler: `~__VENDOR__~` v`~format(`%u.%03u`, version_major, version_minor);

static immutable string PAGE_HELP =
`Usage: motoori [options...]

Options`;

void clipage(string arg)
{
    import core.stdc.stdlib : exit;
    final switch (arg) {
    case "version": arg = PAGE_VERSION; break;
    case "license": arg = PAGE_LICENSE; break;
    }
    writeln(arg);
    exit(0);
}

int main(string[] args)
{
    string odatafolder = "data";
    string oaboutfile;
    ushort port = 8999;
    bool all;
    GetoptResult optres = void;
    try
    {
        optres = getopt(args, config.caseSensitive,
        "from-folder",  "Load data from folder (default='data')", &odatafolder,
        "about-file",   "HTML fragment to include on the About page", &oaboutfile,
        "all",          "Listen to all addresses (default: 127.0.0.1 only)", &all,
        "base-url",     "Origin for canonical URLs (default: request Host)", &base_url,
        "port",         "Listen to port (default=8999)", &port,
        "version",      "Show the version screen and exit.", &clipage,
        "license",      "Show the license screen and exit.", &clipage,
        );
    }
    catch (Exception ex)
    {
        stderr.writeln("error: ", ex.msg);
        return 1;
    }
    
    if (optres.helpWanted)
    {
        optres.options[$-1].help = "Show this help screen and exit.";
        writeln(PAGE_HELP);
        foreach (Option opt; optres.options) {
            with (opt) if (optShort)
                writefln("%s, %-12s  %s", optShort, optLong, help);
            else
                writefln("    %-12s  %s", optLong, help);
        }
        return 0;
    }
    
    // Paths are appended verbatim, so the origin must not end in one
    base_url = base_url.stripRight("/");

    if (oaboutfile)
    {
        try loadAboutFile(oaboutfile);
        catch (Exception ex)
        {
            stderr.writeln("error: ", ex.msg);
            return 1;
        }
    }

    write("Loading database..."); stdout.flush();
    databaseLoadFromFolder(odatafolder);
    writeln(" OK");
    
    debug
        writeln("Public resources served from disk (debug build)");
    else
        writeln("Pre-caching public resources");

    debug {} else site_etag = makeETag(Clock.currStdTime);

    // vibe-http has:
    // - much longer compile times and memory usage
    // - issues compiling with specific compilers
    HTTPServer http = new HTTPServer()
        .requestCheck(toDelegate(&checkETag))
        .onError((ref HTTPRequest req, Exception ex)
        {
            // Clients of the API get told what went wrong in the format they asked for
            if (isAPIPath(req.path))
            {
                if (HTTPServerException httpex = cast(HTTPServerException)ex)
                    replyAPIError(req, httpex.status, httpex.msg);
                else
                    replyAPIError(req, 500, "Internal Error");
                return;
            }

            HTTPReply buffer = HTTPReply.create(4 * 1024);

            prepareHeader(buffer, req, "OEDB", null, null, ActiveTab.none, null, true);

            int status = void;
            if (HTTPServerException httpex = cast(HTTPServerException)ex)
            {
                status = httpex.status;
                buffer.writef(`<h1>%s - %s</h1>`, httpex.status, httpex.msg);
            }
            else
            {
                status = 500;
                buffer.put(`<h1>500 - Internal Error</h1>`);
            }
            
            buffer.put(`<p class="center">Something broken? You can <a href="/about#contact">contact me</a>.</p>`);
            buffer.put(`<p class="center"><a href="/">Take me home</a></p>`);
            
            debug // Exception data
            {
                buffer.put(`<pre>`);
                buffer.put(ex.toString());
                buffer.put(`</pre>`);
            }
            
            prepareFooter(buffer);

            req.reply(status, buffer, "text/html");
        })
        .addRoute("GET", "/", (ref HTTPRequest req)
        {
            HTTPReply buffer = HTTPReply.create(4 * 1024);
            
            DatabaseStatistics dbstats = databaseStatistics();
            
            prepareHeader(buffer, req, "OEDB",
                "Online database of error codes and messages from Microsoft Windows "~
                "and C runtimes, searchable by code, symbolic name, or message text.",
                "/", ActiveTab.none);

            buffer.put(
                `<div class="hero">`~
                `<h1 class="title">Online Error Database</h1>`~
                `<p class="tagline">`~
                `Documenting error codes and messages found on various platforms, `~
                `such as Microsoft&reg; Windows&reg; `~
                `and C runtimes at the same, convenient place.`~
                `</p>`~
                // Autofocused: looking a code up is the only thing this page is for.
                `<form action="/search" role="search" class="herosearch">`~
                `<label class="visually-hidden" for="hero-search-input">Search error codes</label>`~
                `<input name="q" id="hero-search-input" autofocus`~
                ` placeholder="Code, symbolic name, or message" />`~
                `<button type="submit" class="button icon-only i i-search" aria-label="Search"></button>`~
                `</form>`~
                // Each example takes a different route through searchExactURL, so
                // the row doubles as the explanation of what the field accepts.
                `<p class="examples">Try `~
                `<a href="/search?q=0x80070005">0x80070005</a>, `~
                `<a href="/search?q=ERROR_ACCESS_DENIED">ERROR_ACCESS_DENIED</a>, `~
                `<a href="/search?q=INACCESSIBLE_BOOT_DEVICE">INACCESSIBLE_BOOT_DEVICE</a>, `~
                `or <a href="/search?q=device+is+not+ready">device is not ready</a>.`~
                `</p>`~
                `</div>`
            );

            buffer.put(`<div class="row stats">`); // class="row"
            putStatCard(buffer, dbstats.totalMessageCount, "Error messages", "/about#database");
            putStatCard(buffer, dbstats.windowsSymbolicCount, "Symbolic names", "/windows/headers");
            putStatCard(buffer, dbstats.windowsModuleCount, "Windows modules", "/windows/modules");
            putStatCard(buffer, dbstats.win32EntryCount, "Win32 constants", "/windows/win32");
            buffer.put(`</div>`); // class="row"

            // The section pages otherwise only list their own subpages, which
            // leaves the bug check, problem code and Win32 listings two clicks
            // deep and unnamed until you get there.
            buffer.put(`<div class="row sections">`); // class="row"
            putSectionCard(buffer, "Windows", "/windows/",
                `Win32, `~ABBR_COM~`, kernel status codes, headers and modules.`,
                [
                    SectionLink("/windows/error-types", "Code formats"),
                    SectionLink("/windows/headers",     "Headers"),
                    SectionLink("/windows/modules",     "Modules"),
                    SectionLink("/windows/bugcodes",    "Bug checks"),
                    SectionLink("/windows/cmprob",      "Device Manager codes"),
                    SectionLink("/windows/win32",       "Win32 listings"),
                ]);
            putSectionCard(buffer, "C Runtimes", "/crt/",
                `The <code>errno</code> values and their messages.`,
                [
                    SectionLink("/crt/msvc", "MSVC"),
                    SectionLink("/crt/gnu",  "Glibc"),
                    SectionLink("/crt/musl", "Musl"),
                ]);
            putSectionCard(buffer, "API", "/api",
                `Every entry here is also served as `~ABBR_JSON~`, without a key or a `~
                `rate limit.`,
                [
                    SectionLink("/api", "Reference"),
                    SectionLink("/api/v1/windows/code/0x80070005", "Example response"),
                ]);
            buffer.put(`</div>`); // class="row"

            prepareFooter(buffer);
            
            req.reply(200, buffer, "text/html");
            collectPeriodically();
        })
        .addRoute("GET", "/about", (ref HTTPRequest req)
        {
            const(char)[] extra = aboutExtra();
            HTTPReply buffer = HTTPReply.create(8 * 1024 + extra.length);
            
            prepareHeader(buffer, req, "About | OEDB",
                "About OEDB: where the error entries come from, the libraries in use, "~
                "and how to get in touch.",
                "/about", ActiveTab.about);
            
            buffer.put(`<h1>About</h1>`);
            buffer.put(
                `<p>`~
                `Inspired by <a href="https://github.com/henrypp">henry++</a>'s `~
                `<a href="https://github.com/henrypp/errorlookup/">errorlookup</a> `~
                `tool, this website contains a list of error messages mechanically `~
                `separated from the Windows operating system and C runtimes to be `~
                `accessible anywhere online.`~
                `</p>`);
            // Error pages point at #contact for anything broken
            buffer.put(`<p id="contact">This website was created by <a href="https://github.com/dd86k/">dd86k</a>.</p>`);
            buffer.writef(`<p>Running Motoori %s, compiled %s.</p>`, PROJECT_VERSION, __TIMESTAMP__);

            if (extra.length)
                buffer.put(extra);

            DatabaseStatistics dbstats = databaseStatistics();

            buffer.put(`<h2 id="database">Database</h2>`);
            buffer.put(`<table class="table">`);
            buffer.put(`<tbody>`);
            buffer.writef(`<tr><td>Error messages</td><td>%d</td></tr>`, dbstats.totalMessageCount);
            buffer.writef(`<tr><td>Windows headers</td><td>%d</td></tr>`, dbstats.windowsHeaderCount);
            buffer.writef(`<tr><td>Windows symbolic names</td><td>%d</td></tr>`, dbstats.windowsSymbolicCount);
            buffer.writef(`<tr><td>Windows modules</td><td>%d</td></tr>`, dbstats.windowsModuleCount);
            buffer.writef(`<tr><td>Windows module messages</td><td>%d</td></tr>`, dbstats.windowsModuleErrorCount);
            buffer.writef(`<tr><td>C runtime messages</td><td>%d</td></tr>`, dbstats.crtMessageCount);
            buffer.writef(`<tr><td>Documented codes</td><td>%d</td></tr>`, dbstats.windowsDocCount);
            buffer.writef(`<tr><td>Win32 code listings</td><td>%d</td></tr>`, dbstats.win32DocCount);
            buffer.writef(`<tr><td>Win32 documented constants</td><td>%d</td></tr>`, dbstats.win32EntryCount);
            buffer.put(`</tbody></table>`);
            
            // Module and message counts are per release, so they add up to more
            // than the totals above: releases share the bulk of their modules
            buffer.put(`<h3>Windows Releases</h3>`);
            buffer.put(`<table class="table">`);
            buffer.put(`<thead><tr><th>Tag</th><th>Release</th><th>Build</th>`~
                `<th>Modules</th><th>Messages</th></tr></thead>`);
            buffer.put(`<tbody>`);
            foreach (ref WindowsRelease release; databaseWindowsReleases())
            {
                buffer.put(`<tr><td>`);
                putReleaseTag(buffer, release);
                buffer.writef(`</td><td>%s</td><td>%s</td><td>%d</td><td>%d</td></tr>`,
                    release.name, release.build,
                    release.moduleCount, release.messageCount);
            }
            buffer.put(`</tbody></table>`);
            
            buffer.put(`<h3>C Runtimes</h3>`);
            buffer.put(`<table class="table">`);
            buffer.put(`<thead><tr><th>Runtime</th><th>Architecture</th><th>Messages</th></tr></thead>`);
            buffer.put(`<tbody>`);
            foreach (ref DatabaseCrt crt; databaseListCrt())
            {
                buffer.writef(
                    `<tr><td>%s C Runtime</td><td>%s</td><td>%d</td></tr>`,
                    crt.full, crt.arch, crt.messages.length);
            }
            buffer.put(`</tbody></table>`);
            
            buffer.put(`<h2>Sources</h2>`);
            buffer.put(
                `<ul>`~
                `<li><a href="https://www.microsoft.com/en-us/download/details.aspx?id=100432">`~
                    `Microsoft Error Lookup Tool version 6.4.5</a> for Windows header entries.</li>`~
                `<li>Microsoft Windows x64 installs for Windows module entries, `~
                    `per release as listed <a href="#database">above</a>.</li>`~
                `<li><a href="https://github.com/MicrosoftDocs/windows-driver-docs">`~
                    `Windows driver documentation</a> for the bug check and Device Manager `~
                    `problem code articles, under the `~
                    `<a href="https://creativecommons.org/licenses/by/4.0/">CC BY 4.0</a> licence.</li>`~
                `<li>Microsoft Windows 11 x64 for `~ABBR_MSVC~` entries.</li>`~
                `<li>Ubuntu 24.04 AMD64 for Glibc entries.</li>`~
                `<li>Alpine 3.18 AMD64 for Musl entries.</li>`~
                `</ul>`
            );
            buffer.put(`<p>And Microsoft [MS-ERREF]: Windows Error Codes v20211116 for HRESULT facilities.</p>`);
            buffer.put(`<h2>Libraries</h2>`);
            buffer.put(`<ul>`);
            buffer.put(`<li><a href="https://jenil.github.io/chota/">Chota CSS Framework 0.8.0</a></li>`);
            buffer.put(`<li><a href="https://feathericons.com/">Feather Icons 4.29</a></li>`);
            buffer.put(`<li><a href="https://github.com/dd86k/ddhttpd">ddhttpd</a></li>`);
            buffer.put(`</ul>`);
            
            prepareFooter(buffer);
            
            req.reply(200, buffer, "text/html");
            collectPeriodically();
        })
        .addRoute("GET", "/api", (ref HTTPRequest req)
        {
            HTTPReply buffer = HTTPReply.create(32 * 1024);
            
            prepareHeader(buffer, req, "API | OEDB",
                "JSON API for the error database: look up Windows codes, symbolic names, "~
                "headers, modules, and C runtime messages.",
                "/api", ActiveTab.api);
            
            buffer.put(`<h1>JSON API</h1>`);
            buffer.put(
                `<p>`~
                `Everything the website shows is also served as `~ABBR_JSON~` under `~
                `<code>/api/v1</code>. All endpoints are <code>GET</code>, need no `~
                `authentication, and are readable from a browser: replies carry `~
                `<code>Access-Control-Allow-Origin: *</code>.`~
                `</p>`~
                `<p>`~
                `The data only changes when a new scan is loaded, so replies are `~
                `cacheable for an hour. There is no rate limit. Please be reasonable.`~
                `</p>`
            );
            
            buffer.put(`<h2>Endpoints</h2>`);
            buffer.put(`<table class="table">`);
            buffer.put(`<thead><tr><th>Endpoint</th><th>Returns</th></tr></thead>`);
            buffer.put(`<tbody>`);
            buffer.put(
                `<tr><td><a href="/api/v1">/api/v1</a></td>`~
                    `<td>Service metadata and the endpoint list</td></tr>`~
                `<tr><td><a href="/api/v1/stats">/api/v1/stats</a></td>`~
                    `<td>Entry counts and the date the data was last updated</td></tr>`~
                `<tr><td><a href="/api/v1/search?q=access+denied">/api/v1/search?q=</a></td>`~
                    `<td>Search over codes and message text, same as the site search</td></tr>`~
                `<tr><td><a href="/api/v1/windows/code/0x80070005">/api/v1/windows/code/{code}</a></td>`~
                    `<td>A code decoded as HRESULT and NTSTATUS, with every module, `~
                    `header, and article defining it. Takes hexadecimal, decimal, or `~
                    `signed decimal.</td></tr>`~
                `<tr><td><a href="/api/v1/windows/error/ERROR_ACCESS_DENIED">/api/v1/windows/error/{symbolic}</a></td>`~
                    `<td>A symbolic name, its code, the modules carrying it, and the `~
                    `documentation for it</td></tr>`~
                `<tr><td><a href="/api/v1/windows/headers">/api/v1/windows/headers</a></td>`~
                    `<td>Every Windows header</td></tr>`~
                `<tr><td><a href="/api/v1/windows/header/winerror.h">/api/v1/windows/header/{header}</a></td>`~
                    `<td>One header with all of its symbolic entries</td></tr>`~
                `<tr><td><a href="/api/v1/windows/modules">/api/v1/windows/modules</a></td>`~
                    `<td>Every Windows module</td></tr>`~
                `<tr><td><a href="/api/v1/windows/module/kernel32.dll">/api/v1/windows/module/{module}</a></td>`~
                    `<td>One module with all of its messages</td></tr>`~
                `<tr><td><a href="/api/v1/windows/releases">/api/v1/windows/releases</a></td>`~
                    `<td>The Windows releases the module scans were taken from</td></tr>`~
                `<tr><td><a href="/api/v1/crt">/api/v1/crt</a></td>`~
                    `<td>The C runtimes on file</td></tr>`~
                `<tr><td><a href="/api/v1/crt/msvc">/api/v1/crt/{runtime}</a></td>`~
                    `<td>One C runtime with all of its messages</td></tr>`
            );
            buffer.put(`</tbody></table>`);
            
            buffer.put(`<h2 id="codes">Codes</h2>`);
            buffer.put(
                `<p>`~
                `Wherever a code appear, on a code lookup, a symbolic entry, `~
                `a module message, it comes as the three forms it gets written `~
                `in, plus the format it most plausibly belongs to.`~
                `</p>`~
                `<pre>`~
                `"code": 2147942405,`~"\n"~
                `"hex": "0x80070005",`~"\n"~
                `"signed": -2147024891,`~"\n"~
                `"kind": "win32InHresult"`~
                `</pre>`~
                `<p>`~
                `All four are <code>null</code> on the handful of names carrying no `~
                `value: the Device Manager problem codes, and the return values and `~
                `hit test results the Win32 documentation lists without one.`~
                `</p>`
            );
            buffer.put(FIELD_TABLE_HEAD);
            putFieldRow(buffer, "code", "number",
                `0 to 4294967295. The value as an unsigned 32-bit integer.`);
            putFieldRow(buffer, "hex", "string",
                `The same value, zero-padded to eight digits. This is the form `~
                `<code>/windows/code/</code> canonicalizes to.`);
            putFieldRow(buffer, "signed", "number",
                `-2147483648 to 2147483647. The same value read as a signed integer, `~
                `which is how shells and runtimes usually print it.`);
            buffer.put(`<tr><td><code>kind</code></td><td>string</td><td>`);
            {
                import std.traits : EnumMembers;
                bool comma;
                foreach (WindowsCodeKind kind; EnumMembers!WindowsCodeKind)
                {
                    if (comma) buffer.put(", ");
                    buffer.writef(`<code>%s</code>`, kind);
                    comma = true;
                }
            }
            buffer.put(`.</td></tr>`);
            buffer.put(FIELD_TABLE_FOOT);
            
            buffer.put(`<h2 id="decoding">Decoding</h2>`);
            buffer.put(
                `<p>`~
                `Code and symbolic lookups carry an <code>hresult</code> and an `~
                `<code>ntstatus</code> object. Both are always present, whatever `~
                `<code>kind</code> says, since either reading is legal for any 32-bit `~
                `value. The <a href="/windows/error-types">error formats page</a> has `~
                `the bit layouts these come from.`~
                `</p>`~
                `<h3><code>hresult</code></h3>`
            );
            buffer.put(FIELD_TABLE_HEAD);
            putFieldRow(buffer, "severity", "boolean",
                `S. <code>true</code> on failure, <code>false</code> on success.`);
            putFieldRow(buffer, "reserved", "boolean",
                `R. <code>false</code> in a well-formed HRESULT, unless `~
                `<code>ntstatus</code> is set, where it belongs to the wrapped severity.`);
            putFieldRow(buffer, "customer", "boolean",
                `C. <code>true</code> for customer-defined values, <code>false</code> `~
                `for Microsoft ones.`);
            putFieldRow(buffer, "ntstatus", "boolean",
                `N. <code>true</code> when the value wraps an NTSTATUS.`);
            putFieldRow(buffer, "reservedX", "boolean",
                `X. <code>false</code> everywhere but the TRK exceptions.`);
            putFieldRow(buffer, "facility", "object",
                `Error source. See <a href="#facility">facility</a>.`);
            putFieldRow(buffer, "code", "number", `0 to 65535. The low 16 bits.`);
            buffer.put(FIELD_TABLE_FOOT);

            buffer.put(`<h3><code>ntstatus</code></h3>`);
            buffer.put(FIELD_TABLE_HEAD);
            putFieldRow(buffer, "severity", "number", `0 to 3.`);
            putFieldRow(buffer, "severityName", "string",
                `<code>STATUS_SEVERITY_SUCCESS</code>, `~
                `<code>STATUS_SEVERITY_INFORMATIONAL</code>, `~
                `<code>STATUS_SEVERITY_WARNING</code>, or `~
                `<code>STATUS_SEVERITY_ERROR</code>.`);
            putFieldRow(buffer, "customer", "boolean",
                `C. <code>true</code> for customer-defined values.`);
            putFieldRow(buffer, "reserved", "boolean",
                `N. <code>false</code> in a well-formed NTSTATUS.`);
            putFieldRow(buffer, "facility", "object",
                `Error source. See <a href="#facility">facility</a>.`);
            putFieldRow(buffer, "code", "number", `0 to 65535. The low 16 bits.`);
            buffer.put(FIELD_TABLE_FOOT);

            buffer.put(`<h3 id="facility"><code>facility</code></h3>`);
            buffer.put(
                `<p>`~
                `Facility numbers are per format: the same id means different things `~
                `under each, and the two lists are on the `~
                `<a href="/windows/error-types#hresult">error formats page</a>.`~
                `</p>`
            );
            buffer.put(FIELD_TABLE_HEAD);
            putFieldRow(buffer, "id", "number",
                `0 to 2047 under <code>hresult</code> (11 bits), 0 to 4095 under `~
                `<code>ntstatus</code> (12 bits).`);
            putFieldRow(buffer, "name", "string or null",
                `Symbolic name, e.g. <code>FACILITY_WIN32</code>. `~
                `<code>null</code> for an id MS-ERREF does not name.`);
            putFieldRow(buffer, "description", "string or null",
                `Short blurb, <code>null</code> alongside an unnamed facility.`);
            buffer.put(FIELD_TABLE_FOOT);

            buffer.put(`<h2 id="entries">Entries</h2>`);
            buffer.put(
                `<p>`~
                `Fields carried by headers, modules, runtimes, and the entries under `~
                `them. A listing gives the summary fields only; the page for a single `~
                `header, module, or runtime adds its entries.`~
                `</p>`
            );
            buffer.put(FIELD_TABLE_HEAD);
            putFieldRow(buffer, "key", "string",
                `Lowercase identifier, and the one to put in a `~ABBR_URL~`. Header names and `~
                `runtimes are reachable by <code>key</code>, modules by `~
                `<code>name</code>.`);
            putFieldRow(buffer, "name", "string",
                `Display name of a header, module, runtime, or release.`);
            putFieldRow(buffer, "description", "string or null",
                `Blurb for a header, module, or symbolic entry. <code>null</code> when `~
                `the source gives none, which is common for symbolic entries.`);
            putFieldRow(buffer, "message", "string",
                `Error text, verbatim. May span several lines and may hold `~
                `<code>%1</code>-style insertion placeholders that Windows fills in at `~
                `runtime, so it is not always a finished sentence.`);
            putFieldRow(buffer, "symbolic", "string",
                `Symbolic name, e.g. <code>ERROR_ACCESS_DENIED</code>.`);
            putFieldRow(buffer, "header", "string",
                `Name of the header defining a symbolic entry, with `~
                `<code>headerKey</code> alongside it for the URL.`);
            putFieldRow(buffer, "module", "string",
                `File name of the module a message was found in.`);
            putFieldRow(buffer, "arch", "string",
                `Architecture a runtime was scanned on.`);
            putFieldRow(buffer, "build", "string or null",
                `Build a module scan was taken on, e.g. <code>10.0.26200.9168</code>.`);
            buffer.put(`<tr><td><code>releases</code></td><td>array of strings</td><td>`);
            buffer.put(`Release keys an entry was found in, currently `);
            {
                bool comma;
                foreach (ref WindowsRelease release; databaseWindowsReleases())
                {
                    if (comma) buffer.put(", ");
                    buffer.writef(`<code>%s</code>`, release.key);
                    comma = true;
                }
            }
            buffer.put(`. Only Windows module data carries these; `~
                `<a href="/api/v1/windows/releases">/api/v1/windows/releases</a> `~
                `describes them. A code with the same value but different text between `~
                `releases is two entries, not one.`~
                `</td></tr>`);
            putFieldRow(buffer, "count", "number",
                `Length of the array in the same reply. On a listing entry, `~
                `<code>messages</code>, <code>modules</code>, and `~
                `<code>symbolics</code> are counts of what the entry's own page returns.`);
            buffer.put(FIELD_TABLE_FOOT);

            buffer.put(`<h2 id="documentation">Documentation</h2>`);
            buffer.put(
                `<p>`~
                `A code or symbolic lookup carries what the Microsoft documentation `~
                `says about the name, in two places: <code>documentation</code> for `~
                `the driver articles (bug checks and Device Manager problem codes), `~
                `and <code>win32</code> for the Win32 code listings. Both hold only `~
                `what no header defines on a code lookup, the rest being an entry of `~
                `<code>headers</code> already; on a symbolic lookup they hold `~
                `everything documenting the name.`~
                `</p>`
            );
            buffer.put(FIELD_TABLE_HEAD);
            putFieldRow(buffer, "documentation", "object, array, or null",
                `One article on a symbolic lookup, <code>null</code> when none `~
                `documents the name; an array of them on a code lookup.`);
            putFieldRow(buffer, "documentation.kind", "string",
                `<code>bugcheck</code> for a stop code, <code>cmprob</code> for a `~
                `Device Manager problem code, the latter being an ordinal rather `~
                `than an error code.`);
            putFieldRow(buffer, "documentation.value", "number",
                `What the article documents: the bug check code, or the number the `~
                `Device Manager shows.`);
            putFieldRow(buffer, "win32", "array",
                `One entry per listing documenting the name. A name can appear in `~
                `several, and the listings do not always agree on its value.`);
            putFieldRow(buffer, "listing", "string",
                `Key of the Win32 listing, for <code>/windows/win32/</code>.`);
            putFieldRow(buffer, "title", "string",
                `Title of the article, as the documentation gives it.`);
            putFieldRow(buffer, "url", "string or null",
                `The article on learn.microsoft.com.`);
            buffer.put(FIELD_TABLE_FOOT);

            buffer.put(`<h2 id="search">Search results</h2>`);
            buffer.writef(
                `<p>`~
                `<code>/api/v1/search</code> takes the same queries as the site: a code `~
                `in any of the three forms, or text to look for in messages. It returns `~
                `at most %u results.`~
                `</p>`,
                searchLimit());
            buffer.put(FIELD_TABLE_HEAD);
            putFieldRow(buffer, "query", "string", `The query, echoed back.`);
            putFieldRow(buffer, "type", "string",
                `<code>windows-module</code>, <code>windows-symbol</code>, `~
                `<code>windows-doc</code>, <code>windows-win32</code>, or `~
                `<code>crt</code>, naming which source the entry came from.`);
            putFieldRow(buffer, "id", "string",
                `How the entry spells its own identifier: a code for `~
                `<code>windows-module</code> and <code>crt</code> results, a symbolic `~
                `name for the other three.`);
            putFieldRow(buffer, "source", "string",
                `The module, header, runtime, or article the entry belongs to.`);
            putFieldRow(buffer, "url", "string",
                `Path of the page for this entry on the site, to hand back to a reader.`);
            putFieldRow(buffer, "excerpt", "string",
                `The matched text with up to 40 characters of either side, `~
                `an ellipsis marking where it was cut. Absent on code queries, which `~
                `match the code alone.`);
            putFieldRow(buffer, "match", "string",
                `The matched substring itself, present whenever `~
                `<code>excerpt</code> is.`);
            buffer.put(FIELD_TABLE_FOOT);

            buffer.put(`<h2 id="errors">Errors</h2>`);
            buffer.put(
                `<p>`~
                `A failed request answers with the matching status code and a body `~
                `holding one <code>error</code> object, in place of whatever the `~
                `endpoint would have returned.`~
                `</p>`
            );
            buffer.put(FIELD_TABLE_HEAD);
            putFieldRow(buffer, "error.status", "number",
                `<code>400</code> for a code that will not parse or a search with no `~
                `<code>q</code>, <code>404</code> for an unknown symbolic name, header, `~
                `module, runtime, or endpoint, <code>500</code> for a server-side fault.`);
            putFieldRow(buffer, "error.message", "string",
                `Short reason, meant to be read rather than matched on.`);
            buffer.put(FIELD_TABLE_FOOT);
            buffer.put(
                `<p>`~
                `A well-formed code is never a 404: the reply decodes it and returns `~
                `empty arrays, since the decoding holds whether or not anything on `~
                `file uses the value.`~
                `</p>`
            );
            
            prepareFooter(buffer);
            
            req.reply(200, buffer, "text/html");
            collectPeriodically();
        })
        //
        // C runtime paths
        //
        .addRoute("GET", "/crt/", (ref HTTPRequest req)
        {
            HTTPReply buffer = HTTPReply.create(4 * 1024);
            
            prepareHeader(buffer, req, "C Runtimes | OEDB",
                "Error codes and messages from the MSVC, Glibc, and Musl C runtimes.",
                "/crt/", ActiveTab.crt);
            
            buffer.put(`<h1>C Runtimes</h1>`);
            buffer.put(`<p>Pages:</p>`);
            buffer.put(`<ul>`);
            buffer.put(`<li><a href="/crt/msvc">Microsoft Visual C Runtime</a></li>`);
            buffer.put(`<li><a href="/crt/gnu">GNU Library for C Runtime</a></li>`);
            buffer.put(`<li><a href="/crt/musl">Musl C Runtime</a></li>`);
            buffer.put(`</ul>`);
            buffer.put(
                `<p>`~
                `Runtimes are frameworks that provide an environment for user `~
                `code to use various utility functions. The C programming language `~
                `environment comes with what's known as the C Runtime ("CRT" for short).`~
                `</p>`
            );
            
            prepareFooter(buffer);
            
            req.reply(200, buffer, "text/html");
            collectPeriodically();
        })
        .addRoute("GET", "/crt/msvc", (ref HTTPRequest req)
        {
            HTTPReply buffer = HTTPReply.create(4 * 1024);
            
            DatabaseCrt crt = databaseCrt("msvc"); // HACK
            
            char[256] descbuf = void;
            prepareHeader(buffer, req, "MSVC | OEDB", crtDescription(descbuf, crt), "/crt/msvc", ActiveTab.crt);

            pageCrt(buffer, crt);

            prepareFooter(buffer, true);
            
            req.reply(200, buffer, "text/html");
            collectPeriodically();
        })
        .addRoute("GET", "/crt/gnu", (ref HTTPRequest req)
        {
            HTTPReply buffer = HTTPReply.create(4 * 1024);
            
            DatabaseCrt crt = databaseCrt("glibc"); // HACK
            
            char[256] descbuf = void;
            prepareHeader(buffer, req, "Glibc | OEDB", crtDescription(descbuf, crt), "/crt/gnu", ActiveTab.crt);

            pageCrt(buffer, crt);

            prepareFooter(buffer, true);
            
            req.reply(200, buffer, "text/html");
            collectPeriodically();
        })
        .addRoute("GET", "/crt/musl", (ref HTTPRequest req)
        {
            HTTPReply buffer = HTTPReply.create(4 * 1024);
            
            DatabaseCrt crt = databaseCrt("musl"); // HACK
            
            char[256] descbuf = void;
            prepareHeader(buffer, req, "Musl | OEDB", crtDescription(descbuf, crt), "/crt/musl", ActiveTab.crt);

            pageCrt(buffer, crt);

            prepareFooter(buffer, true);
            
            req.reply(200, buffer, "text/html");
            collectPeriodically();
        })
        //
        // Windows paths
        //
        .addRoute("GET", "/windows/", (ref HTTPRequest req)
        {
            HTTPReply buffer = HTTPReply.create(4 * 1024);
            
            prepareHeader(buffer, req, "Windows | OEDB",
                "The Windows error system: code formats, the modules and headers "~
                "defining them, and the releases they were scanned from.",
                "/windows/", ActiveTab.windows);
            
            buffer.put(`<h1>Windows Error System</h1>`);
            buffer.put(`<p>Pages:</p>`);
            buffer.put(`<ul>`);
            buffer.put(`<li><a href="/windows/error-types">Error code formats</a></li>`);
            buffer.put(`<li><a href="/windows/modules">List by module</a></li>`);
            buffer.put(`<li><a href="/windows/headers">List by header</a></li>`);
            buffer.put(`<li><a href="/windows/bugcodes">Bug check codes, by subsystem</a></li>`);
            buffer.put(`<li><a href="/windows/cmprob">Device Manager problem codes</a></li>`);
            buffer.put(`<li><a href="/windows/win32">Win32 code listings</a></li>`);
            buffer.put(`</ul>`);
            buffer.put(
                `<p>`~
                `The Microsoft Windows operating system uses a variety of `~
                ABBR_API~`s from various `~
                `subsystems with different error code formats.`~
                `</p>`~
                `<p>`~
                `The online database contains error codes, symbolic names, `~
                `descriptions, and messages from various official Microsoft `~
                `sources, including the modules available on the operating system.`~
                `</p>`~
                `<p>`~
                `All error code values and structure tables described in the Windows pages `~
                `use the little-endian memory ordering for multi-bit and multi-byte `~
                `definitions.`~
                `</p>`~
                `<p>`~
                `The different error code types are listed below. The `~
                `following links detail each type of error codes seen across the `~
                `Windows ecosystem.`~
                `</p>`
            );
            
            // Legend for the "Found in" tags used on module pages
            buffer.put(`<h2>Scanned Releases</h2>`);
            buffer.put(`<p>Module messages are tagged with the releases they were found on.</p>`);
            buffer.put(`<table>`);
            buffer.put(`<thead><tr><th>Tag</th><th>Release</th><th>Build</th></tr></thead>`);
            buffer.put(`<tbody>`);
            foreach (ref WindowsRelease release; databaseWindowsReleases())
            {
                buffer.put(`<tr><td>`);
                putReleaseTag(buffer, release);
                buffer.writef(`</td><td>%s</td><td>%s</td></tr>`, release.name, release.build);
            }
            buffer.put(`</tbody></table>`);

            prepareFooter(buffer);
            
            req.reply(200, buffer, "text/html");
            collectPeriodically();
        })
        .addRoute("GET", "/windows/error-types", (ref HTTPRequest req)
        {
            HTTPReply buffer = HTTPReply.create(16 * 1024);
            
            prepareHeader(buffer, req, "Windows Error Types | OEDB",
                "The Win32, HRESULT, NTSTATUS, and LSTATUS error code formats "~
                "explained, with their bit layouts and facility codes.",
                "/windows/error-types", ActiveTab.windows);
            
            buffer.put(
                `<p class="breadcrumb"><a href="/windows/">Windows</a> / Error types</p>`~
                `<h1>Windows Error Formats</h1>`~
                `<p>Windows contains a vast number of error codes in various formats. `~
                `This document explains the Win32, HRESULT, NTSTATUS, and LSTATUS error codes.</p>`~
                `<h2 id="win32">Win32</h2>`~
                `<p>`~
                `Win32 `~ABBR_API~` error `~
                `codes are possibly the most known code structure in Windows. These codes `~
                `are used for various modules including the user-mode kernel modules (<code>ntdll.dll</code>).`~
                `</p>`~
                `<p>`~
                `All Windows error code should fit under 16-bit numbers between 0x0 (0) to `~
                `0xffff (65,535). However, some error codes may use a 32-bit number space `~
                `with extended fields (ie, <a href="#hresult">HRESULT</a>).`~
                `</p>`~
                `<h2 id="hresult">HRESULT</h2>`~
                `<p>`~
                `HRESULT codes are used under the `~ABBR_COM~` `~
                `system`~
                `</p>`~
                `<p>`~
                `The table below denotes the structure of a HRESULT code.`~
                `</p>`~
                `<table class="table bits">`~
                `<tr>`~
                    `<th>31</th><th>30</th><th>29</th><th>28</th><th>27</th><th colspan="11">`~
                    `<span style="float:left">26</span><span style="float: right">16</span>`~
                    `</th>`~
                `</tr>`~
                `<tr>`~
                    `<td>S</td><td>R</td><td>C</td><td>N</td><td>X</td><td colspan="11">Facility</td>`~
                `</tr>`~
                `<tr>`~
                    `<th colspan="16"><span style="float: left">15</span><span style="float: right">0</span></th>`~
                `</tr>`~
                `<tr>`~
                    `<td colspan="16">Code</td>`~
                `</tr>`~
                `</table>`~
                `<p>Legend</p>`~
                `<ul>`~
                `<li>S (1 bit): Severity. If set, indicates a failure result. If clear, indicates a success result.</li>`~
                `<li>R (1 bit): Reserved. This bit must be cleared.</li>`~
                `<li>C (1 bit): Customer. Set for customer-defined values. All Microsoft values have this bit cleared.</li>`~
                `<li>N (1 bit): NTSTATUS if set.</li>`~
                `<li>X (1 bit): Reserved. Should be cleared, at the exception of a few codes described further below.</li>`~
                `<li>Facility (11 bits): Error source. A list of facilities are listed further below.</li>`~
                `<li>Code (16 bits): Error code.</li>`~
                `</ul>`~
                `<h3>HRESULT Facilities</h3>`~
                `<p>The table below lists facilities defined in the MS-ERREF specification.</p>`~
                `<table class="table">`~
                `<thead><tr><th>Name</th><th>Value</th><th>Description</th></tr></thead>`~
                `<tbody>`
            );
            immutable(WindowsFacility)[] hresult_facility_list = getWindowsHResultFacilities();
            foreach (facility; hresult_facility_list)
            {
                buffer.writef(
                    `<tr>`~
                    `<td>%s</td><td>%s</td><td>%s</td>`~
                    `</tr>`,
                    facility.id, facility.name, facility.description
                );
            }
            buffer.put(`</tbody></table>`);
            
            buffer.put(
                `<p>Some HRESULT codes, as exceptions, have the X bit set. They are listed below.</p>`~
                `<table class="table">`~
                `<thead><tr><th>Name</th><th>Value</th></tr></thead>`~
                `<tbody>`~
                `<tr><td>0x0DEAD100</td><td>TRK_S_OUT_OF_SYNC</td></tr>`~
                `<tr><td>0x0DEAD102</td><td>TRK_VOLUME_NOT_FOUND</td></tr>`~
                `<tr><td>0x0DEAD103</td><td>TRK_VOLUME_NOT_OWNED</td></tr>`~
                `<tr><td>0x0DEAD107</td><td>TRK_S_NOTIFICATION_QUOTA_EXCEEDED</td></tr>`~
                `<tr><td>0x8DEAD01B</td><td>TRK_E_NOT_FOUND</td></tr>`~
                `<tr><td>0x8DEAD01C</td><td>TRK_E_VOLUME_QUOTA_EXCEEDED</td></tr>`~
                `<tr><td>0x8DEAD01E</td><td>TRK_SERVER_TOO_BUSY</td></tr>`~
                `</tbody>`~
                `</table>`~
                `<p>`~
                `Converting Win32 error codes to an HRESULT code is done with the`~
                `following C macro.`~
                `</p>`~
                `<pre>`~
                `#define FACILITY_WIN32 0x0007`~"\n"~
                `#define __HRESULT_FROM_WIN32(x) ((HRESULT)(x) <= 0 ? ((HRESULT)(x)) : ((HRESULT) (((x) & 0x0000FFFF) | (FACILITY_WIN32 << 16) | 0x80000000)))`~
                `</pre>`~
                `<h2 id="ntstatus">NTSTATUS</h2>`~
                `<p>`~
                `NTSTATUS error codes are typically used for low-level operations `~
                `such as machine check exceptions, debugger API, and the `~
                ABBR_WOW64~` 32-bit `~
                `application layer, communicated from the WindowsNT kernel.`~
                `</p>`~
                `<p>These codes are defined in <code>Ntdef.h</code> and have the following structure.</p>`~
                `<table class="table bits">`~
                `<tr>`~
                `<th colspan="2"><span style="float: left">31</span> <span style="float: right">30</span></th>`~
                `<th>29</th>`~
                `<th>28</th>`~
                `<th colspan="12"><span style="float: left">27</span> <span style="float: right">16</span></th>`~
                `</tr>`~
                `<tr>`~
                `<td colspan="2">Sev</td>`~
                `<td>C</td>`~
                `<td>N</td>`~
                `<td colspan="12">Facility</td>`~
                `</tr>`~
                `<tr>`~
                `<th colspan="16"><span style="float: left">15</span> <span style="float: right">0</span></th>`~
                `</tr>`~
                `<tr>`~
                `<td colspan="16">Code</td>`~
                `</tr>`~
                `</table>`~
                `<p>Legend</p>`~
                `<ul>`~
                `<li>Sev (2 bits): Severity. Severity values are listed further below.</li>`~
                `<li>C (1 bit): Customer. Microsoft codes have this bit cleared.</li>`~
                `<li>N (1 bit): Reserved. Must be cleared so it can correspond to a HRESULT.</li>`~
                `<li>Facility (12 bits): Source facility.</li>`~
                `<li>Code (16 bits): Error code.</li>`~
                `</ul>`~
                `<h3>NTSTATUS Severities</h3>`~
                `<table class="table">`~
                `<tr>`~
                `<th>Value</th>`~
                `<th>Name</th>`~
                `<th>Description</th>`~
                `</tr>`~
                `<tr>`~
                `<td>0x0</td>`~
                `<td>STATUS_SEVERITY_SUCCESS</td>`~
                `<td>Success.</td>`~
                `</tr>`~
                `<tr>`~
                `<td>0x0</td>`~
                `<td>STATUS_SEVERITY_SUCCESS</td>`~
                `<td>Success.</td>`~
                `</tr>`~
                `<tr>`~
                `<td>0x1</td>`~
                `<td>STATUS_SEVERITY_INFORMATIONAL</td>`~
                `<td>Informational.</td>`~
                `</tr>`~
                `<tr>`~
                `<td>0x2</td>`~
                `<td>STATUS_SEVERITY_WARNING</td>`~
                `<td>Warning.</td>`~
                `</tr>`~
                `<tr>`~
                `<td>0x3</td>`~
                `<td>STATUS_SEVERITY_ERROR</td>`~
                `<td>Error.</td>`~
                `</tr>`~
                `</table>`
            );
            
            buffer.put(
                `<h3>NTSTATUS Facilities</h3>`~
                `<p>The table below lists facilities defined in the MS-ERREF specification.</p>`~
                `<table class="table">`~
                `<thead><tr><th>Name</th><th>Value</th><th>Description</th></tr></thead>`~
                `<tbody>`
            );
            immutable(WindowsFacility)[] ntstatus_facility_list = getWindowsNtstatusFacilities();
            foreach (facility; ntstatus_facility_list)
            {
                buffer.writef(
                    `<tr>`~
                    `<td>%s</td><td>%s</td><td>%s</td>`~
                    `</tr>`,
                    facility.id, facility.name, facility.description
                );
            }
            buffer.put(`</tbody></table>`);
            
            buffer.put(
                `<h2 id="lstatus">LSTATUS</h2>`~
                `<p>`~
                `The LSTATUS codes are legacy error codes used in some Windows functions. `~
                `The 'L' in LSTATUS connotates the Windows <code>LONG</code> data type, `~
                `defined in winreg.h as <code>LONG</code> under WinNT.h. `~
                `The <code>LONG</code> data type is defined as the C <code>long</code> data type.`~
                `</p>`~
                `<p>`~
                `Functions returning LSTATUS codes, such as the low-level Windows Registry API `~
                `(winreg.h), intially introduced in Window 3.1 (1992), and the `~
                `Windows Shell API (Shlwapi.h), do not seem to set the thread's last error code `~
                `(for example, using <code>SetLastError</code>), resulting in confusing `~
                `<code>GetLastError</code> results.`~
                `</p>`~
                `<p>`~
                `These error codes can also be used directly for <code>FormatMessage</code> `~
                `with <code>FORMAT_MESSAGE_FROM_SYSTEM</code>.`~
                `</p>`
            );
            
            prepareFooter(buffer);
            
            req.reply(200, buffer, "text/html");
            collectPeriodically();
        })
        .addRoute("GET", "/windows/modules", (ref HTTPRequest req)
        {
            WindowsModule[] modulelist = databaseWindowsModules();

            size_t rowmarkup = ROW_MARKUP + releaseTagsMarkup();
            size_t reserve = PAGE_MARKUP;
            foreach (ref mod; modulelist)
                reserve += mod.name.length * 2 + mod.description.length + rowmarkup;

            HTTPReply buffer = HTTPReply.create(reserve);

            prepareHeader(buffer, req, "Windows Modules | OEDB",
                "Windows modules (DLLs and executables) carrying error messages, "~
                "with the releases each one was found in.",
                "/windows/modules", ActiveTab.windows);
            
            buffer.put(
                `<p class="breadcrumb"><a href="/windows/">Windows</a> / Modules</p>`~
                `<h1>Windows Modules</h1>`~
                `<p>`~
                `A module is a file holding code and resources. On Windows, most are `~
                `Dynamic-Link Libraries (DLL files), loaded into memory on demand by `~
                `whatever program needs them. Other systems call these shared libraries. `~
                `A few of the modules listed below are executables, drivers, or control `~
                `panel items instead.`~
                `</p>`~
                `<p>`~
                `Resources include images, certificates, and pieces of text. Error messages `~
                `are one such resource. On modern Windows they are not stored in the module `~
                `itself: each module's messages sit beside it in a Multilingual User `~
                `Interface (MUI) file, one per language. The entries below were read from `~
                `the English MUI of each module.`~
                `</p>`
            );
            
            putTableFilter(buffer, "modules", "Filter modules");
            buffer.put(
                `<table class="table" id="modules">`~
                `<thead><tr><th>Name</th><th>Found in</th><th>Description</th></tr></thead>`~
                `<tbody>`
            );
            size_t count;
            foreach (mod; modulelist)
            {
                ++count;
                buffer.put(`<tr>`);
                buffer.writef(`<td><a href="/windows/module/%s">%s</a></td>`, mod.name, mod.name);
                buffer.put(`<td>`);
                putWindowsOS(buffer, mod.os);
                buffer.put(`</td>`);
                buffer.writef(`<td>%s</td>`, mod.description);
                buffer.put(`</tr>`);
            }
            buffer.put(`</tbody>`);
            buffer.writef(`<tfoot><tr><td colspan="3">%s %s</td></tr></tfoot>`,
                count,
                plural(count,"entry","entries"));
            buffer.put(`</table>`);
            
            prepareFooter(buffer, true);

            req.reply(200, buffer, "text/html");
            collectPeriodically();
        })
        .addRoute("GET", "/windows/headers", (ref HTTPRequest req)
        {
            WindowsHeader[] winheaders = databaseWindowsHeaders();

            size_t reserve = PAGE_MARKUP;
            foreach (ref hdr; winheaders)
                reserve += hdr.name.length + hdr.key.length + hdr.description.length + ROW_MARKUP;

            HTTPReply buffer = HTTPReply.create(reserve);

            prepareHeader(buffer, req, "Windows Headers | OEDB",
                "Windows header files defining error codes and their symbolic names.",
                "/windows/headers", ActiveTab.windows);
            
            buffer.put(
                `<p class="breadcrumb"><a href="/windows/">Windows</a> / Headers</p>`~
                `<h1>Windows Headers</h1>`~
                `<p>`~
                `In computer software developments, a header file in C and C++ programming `~
                `is a file often containing definitions of types, structures, external `~
                `functions, and constant expressions that can be reused across multiple `~
                `source files.`~
                `</p>`~
                `<p>`~
                `While official Windows header files can be found in the Windows `~ABBR_SDK~` `~
                `and Visual Studio installations, the current source is from the convenient `~
                `Microsoft Error Lookup tool.`~
                `</p>`
            );
            buffer.put(`<p>A list of headers can be found below.</p>`);
            
            putTableFilter(buffer, "headers", "Filter headers");
            buffer.put(`<table class="table" id="headers">`);
            buffer.put(`<thead><tr><th>Name</th><th>Abstract</th></tr></thead>`);
            buffer.put(`<tbody>`);
            size_t count;
            foreach (hdr; winheaders)
            {
                ++count;
                buffer.put(`<tr>`);
                buffer.writef(`<td><a href="/windows/header/%s">%s</a></td>`, hdr.key, hdr.name);
                buffer.writef(`<td>%s</td>`, hdr.description);
                buffer.put(`</tr>`);
            }
            buffer.put(`</tbody>`);
            buffer.writef(`<tfoot><tr><td colspan="2">%s %s</td></tr></tfoot>`,
                count,
                plural(count,"entry","entries"));
            buffer.put(`</table>`);
            
            prepareFooter(buffer, true);

            req.reply(200, buffer, "text/html");
            collectPeriodically();
        })
        .addRoute("GET", "/windows/bugcodes", (ref HTTPRequest req)
        {
            BugCodeRow[] rows = bugCodeRows();

            size_t reserve = PAGE_MARKUP;
            foreach (ref row; rows)
                reserve += row.name.length + row.abstract_.length + ROW_MARKUP;

            HTTPReply buffer = HTTPReply.create(reserve);

            prepareHeader(buffer, req, "Bug Check Codes | OEDB",
                "Every bug check (blue screen stop code) Windows defines, grouped by "~
                "the part of the system it comes from.",
                "/windows/bugcodes", ActiveTab.windows);

            buffer.put(
                `<p class="breadcrumb"><a href="/windows/">Windows</a> / Bug check codes</p>`~
                `<h1>Bug Check Codes</h1>`~
                `<p>`~
                `A bug check is what the kernel raises when it cannot keep running safely: `~
                `it stops the machine, writes a dump, and shows the code on the blue screen. `~
                `The codes come from <a href="/windows/header/bugcodes.h">bugcodes.h</a>, `~
                `which lists them in numeric order and says nothing about what part of the `~
                `system each one belongs to. They are grouped here by hand, so that reading `~
                `down one subsystem is possible at all.`~
                `</p>`~
                `<p>`~
                `Codes tagged <span class="tag is-small">live dump</span> are the exception `~
                `to the halt: the system captures a dump of itself and carries on running.`~
                `</p>`
            );

            // Jump list, since the page is far taller than a screen
            buffer.put(`<ul class="grouplist">`);
            foreach (ref immutable(BugCodeGroup) group; bugcodeGroups)
            {
                size_t count;
                foreach (ref row; rows)
                    count += row.category == group.category;
                if (count == 0)
                    continue;

                buffer.writef(`<li><a href="#%s">%s</a> (%d)</li>`,
                    group.category, group.name, count);
            }
            buffer.put(`</ul>`);

            size_t total;
            foreach (ref immutable(BugCodeGroup) group; bugcodeGroups)
            {
                size_t count;
                foreach (ref row; rows)
                    count += row.category == group.category;
                if (count == 0)
                    continue;

                buffer.writef(`<h2 id="%s">%s</h2>`, group.category, group.name);
                buffer.writef(`<p>%s</p>`, group.description);
                buffer.put(`<table class="table">`);
                buffer.put(`<thead><tr><th>Code</th><th>Symbolic</th><th>Abstract</th></tr></thead>`);
                buffer.put(`<tbody>`);
                foreach (ref row; rows)
                {
                    if (row.category != group.category)
                        continue;

                    ++total;
                    char[32] codebuf = void;
                    char[32] urlbuf = void;
                    buffer.writef(
                        `<tr>`~
                        `<td><a href="/windows/code/%s">%s</a></td>`~
                        `<td><a href="/windows/error/%s">%s</a>`,
                        sformatWindowsCodeURL(urlbuf, row.id),
                        sformatWindowsCodeURL(codebuf, row.id),
                        row.key, row.name
                    );
                    if (row.livedump)
                        buffer.put(` <span class="tag is-small">live dump</span>`);
                    buffer.writef(`</td><td>%s</td></tr>`, row.abstract_);
                }
                buffer.put(`</tbody>`);
                buffer.writef(`<tfoot><tr><td colspan="3">%s %s</td></tr></tfoot>`,
                    count, plural(count,"entry","entries"));
                buffer.put(`</table>`);
            }

            buffer.writef(`<p>%s %s in total.</p>`, total, plural(total,"code","codes"));

            prepareFooter(buffer);

            req.reply(200, buffer, "text/html");
            collectPeriodically();
        })
        .addRoute("GET", "/windows/cmprob", (ref HTTPRequest req)
        {
            // The Device Manager shows the number, so the number is what a
            // reader scans down, not the name the article is filed under
            WindowsDoc[] docs;
            foreach (ref WindowsDoc doc; databaseWindowsDocs())
            {
                if (doc.kind == "cmprob")
                    docs ~= doc;
            }
            sort!("a.id < b.id")(docs);

            size_t reserve = PAGE_MARKUP;
            foreach (ref WindowsDoc doc; docs)
                reserve += doc.name.length + doc.description.length + ROW_MARKUP;

            HTTPReply buffer = HTTPReply.create(reserve);

            prepareHeader(buffer, req, "Device Manager Problem Codes | OEDB",
                "Every CM_PROB problem code the Device Manager reports against a "~
                "device, with what each one means.",
                "/windows/cmprob", ActiveTab.windows);

            buffer.put(
                `<p class="breadcrumb"><a href="/windows/">Windows</a> / Problem codes</p>`~
                `<h1>Device Manager Problem Codes</h1>`~
                `<p>`~
                `A problem code is what the Plug and Play manager records against a device `~
                `it could not bring up, and what the Device Manager shows in its place. `~
                `It is an ordinal rather than an error code: the value is only meaningful `~
                `next to the device it was set on, so these get no code page.`~
                `</p>`
            );

            putTableFilter(buffer, "cmprob", "Filter problem codes");
            buffer.put(`<table class="table" id="cmprob">`);
            buffer.put(`<thead><tr><th>Code</th><th>Symbolic</th><th>Abstract</th></tr></thead>`);
            buffer.put(`<tbody>`);

            size_t count;
            foreach (ref WindowsDoc doc; docs)
            {
                ++count;
                buffer.writef(
                    `<tr><td>%s</td><td><a href="/windows/error/%s">%s</a></td><td>`,
                    doc.decId, doc.key, doc.name);
                putText(buffer, doc.description);
                buffer.put(`</td></tr>`);
            }

            buffer.put(`</tbody>`);
            buffer.writef(`<tfoot><tr><td colspan="3">%s %s</td></tr></tfoot>`,
                count, plural(count,"entry","entries"));
            buffer.put(`</table>`);

            prepareFooter(buffer, true);

            req.reply(200, buffer, "text/html");
            collectPeriodically();
        })
        .addRoute("GET", "/windows/win32", (ref HTTPRequest req)
        {
            Win32Doc[] docs = databaseWin32Docs();

            size_t reserve = PAGE_MARKUP;
            foreach (ref Win32Doc doc; docs)
                reserve += doc.title.length + doc.description.length + ROW_MARKUP;

            HTTPReply buffer = HTTPReply.create(reserve);

            prepareHeader(buffer, req, "Win32 Code Listings | OEDB",
                "The error, status and return code listings of the Win32 documentation, "~
                "with the constants each one defines.",
                "/windows/win32", ActiveTab.windows);

            buffer.put(
                `<p class="breadcrumb"><a href="/windows/">Windows</a> / Win32</p>`~
                `<h1>Win32 Code Listings</h1>`~
                `<p>`~
                `The Win32 documentation groups its failure codes into reference articles, `~
                `one per subsystem: the sockets errors in one, the WinINet ones in another, `~
                `the COM ones spread across ten. Each is listed below with the header it `~
                `belongs to, where it names one, and every constant it defines.`~
                `</p>`~
                `<p>`~
                `These listings are the only source here for names that never reached a `~
                `header dump, and they carry a sentence of prose for names that did.`~
                `</p>`
            );

            putTableFilter(buffer, "win32", "Filter listings");
            buffer.put(`<table class="table" id="win32">`);
            buffer.put(`<thead><tr><th>Listing</th><th>Header</th><th>Codes</th></tr></thead>`);
            buffer.put(`<tbody>`);

            size_t total;
            foreach (ref Win32Doc doc; docs)
            {
                total += doc.entries.length;

                buffer.writef(`<tr><td><a href="/windows/win32/%s">%s</a></td><td>`,
                    doc.key, doc.title);
                if (doc.header.length)
                    putHeaderRef(buffer, doc.header);
                buffer.writef(`</td><td>%d</td></tr>`, doc.entries.length);
            }

            buffer.put(`</tbody>`);
            buffer.writef(`<tfoot><tr><td colspan="3">%s %s, %s %s</td></tr></tfoot>`,
                docs.length, plural(docs.length,"listing","listings"),
                total, plural(total,"constant","constants"));
            buffer.put(`</table>`);

            prepareFooter(buffer, true);

            req.reply(200, buffer, "text/html");
            collectPeriodically();
        })
        .addRoute("GET", "/windows/win32/:listing", (ref HTTPRequest req)
        {
            string qlisting = req.params["listing"];
            if (qlisting.length == 0)
                throw new HTTPServerException(HTTPStatus.badRequest);

            char[256] keybuf = void;
            const(char)[] key = toLowerBuf(keybuf, qlisting);
            if (key is null)
                throw new HTTPServerException(HTTPStatus.badRequest);

            Win32Doc doc = databaseWin32Doc(key);
            if (doc.key == string.init)
                throw new HTTPServerException(HTTPStatus.notFound);

            size_t reserve = PAGE_MARKUP + doc.html.length;
            foreach (ref Win32Entry entry; doc.entries)
                reserve += entry.name.length + entry.description.length + ROW_MARKUP;

            HTTPReply buffer = HTTPReply.create(reserve);

            // Several listings are titled no more than "Error Messages", which
            // only the header tells apart, and a tab or a search result has
            // nothing else to go on
            char[256] titlebuf = void;
            char[256] canonbuf = void;
            prepareHeader(buffer, req,
                cast(string)(doc.header.length ?
                    sformat(titlebuf, "%s (%s) | OEDB", doc.title, doc.header) :
                    sformat(titlebuf, "%s | OEDB", doc.title)),
                doc.description,
                cast(string)sformat(canonbuf, "/windows/win32/%s", doc.key),
                ActiveTab.windows);

            buffer.writef(
                `<p class="breadcrumb">`~
                `<a href="/windows/">Windows</a> / `~
                `<a href="/windows/win32">Win32</a> / `~
                `%s</p>`~
                `<h1>%s</h1>`,
                doc.title, doc.title
            );

            if (doc.header.length)
            {
                buffer.put(`<p>Header: `);
                putHeaderRef(buffer, doc.header);
                buffer.put(`</p>`);
            }

            if (doc.html.length)
            {
                buffer.put(`<div class="doc">`);
                buffer.put(doc.html);
                buffer.put(`</div>`);
            }

            bool filter = doc.entries.length >= FILTER_MIN_ROWS;
            if (filter)
                putTableFilter(buffer, "codes", "Filter codes");

            buffer.put(`<table class="table" id="codes">`);
            buffer.put(`<thead><tr><th>Symbolic</th><th>Code</th><th>Description</th></tr></thead>`);
            buffer.put(`<tbody>`);
            foreach (ref Win32Entry entry; doc.entries)
            {
                buffer.writef(`<tr><td><a href="/windows/error/%s">%s</a></td><td>`,
                    entry.key, entry.name);

                if (entry.origId.length)
                {
                    char[32] codebuf = void;
                    buffer.writef(`<a href="/windows/code/%s">%s</a>`,
                        sformatWindowsCodeURL(codebuf, entry.id), entry.origId);
                }

                buffer.put(`</td><td>`);
                putText(buffer, entry.description);
                buffer.put(`</td></tr>`);
            }
            buffer.put(`</tbody>`);
            buffer.writef(`<tfoot><tr><td colspan="3">%s %s</td></tr></tfoot>`,
                doc.entries.length, plural(doc.entries.length,"entry","entries"));
            buffer.put(`</table>`);

            putDocSource(buffer, doc.url, "Win32 documentation");

            prepareFooter(buffer, filter);

            req.reply(200, buffer, "text/html");
            collectPeriodically();
        })
        .addRoute("GET", "/search", (ref HTTPRequest req)
        {
            import std.datetime.stopwatch : StopWatch;
            
            string query = req.query("q");
            if (query == null)
                throw new HTTPServerException(HTTPStatus.badRequest);
            
            char[256] urlbuf = void;
            string exact = searchExactURL(urlbuf, query);
            if (exact)
            {
                req.redirect(302, exact);
                return;
            }
            
            string escaped = escapeHtml(query);
            
            StopWatch sw;
            sw.start();
            SearchResult[] results = search(query);
            sw.stop();
            
            HTTPReply buffer = HTTPReply.create(32 * 1024);
            
            // No canonical: every query is its own URL and robots.txt keeps
            // crawlers out of here anyway.
            prepareHeader(buffer, req, "Search | OEDB",
                "Search Windows and C runtime error codes, symbolic names, and messages.",
                null, ActiveTab.none, escaped);
            
            buffer.writef(`<h1>Results for "%s"</h1>`, escaped);
            
            if (results.length)
            {
                import std.format : sformat;
                char[200] urlcodebuf = void;
                string url_code = void;
                string url_title = void;
                string title_type = void;

                buffer.writef(`<p>%s results - %s</p>`, results.length, sw.peek());

                foreach (result; results)
                {
                    buffer.put(`<article class="result">`);
                    
                    final switch (result.type) {
                    case "windows-module":
                        title_type = "Windows modules";
                        url_title = cast(string)result.origId;
                        url_code = cast(string)sformat(urlcodebuf, "/windows/code/%s", result.origId);
                        break;
                    case "windows-symbol":
                        title_type = "Windows headers";
                        url_title = cast(string)result.origId;
                        url_code = cast(string)sformat(urlcodebuf, "/windows/error/%s", result.origId);
                        break;
                    case "windows-win32":
                        title_type = "Win32 documentation";
                        url_title = cast(string)result.origId;
                        url_code = cast(string)sformat(urlcodebuf, "/windows/error/%s", result.origId);
                        break;
                    case "windows-doc":
                        title_type = "Windows documentation";
                        url_title = cast(string)result.origId;
                        url_code = cast(string)sformat(urlcodebuf, "/windows/error/%s", result.origId);
                        break;
                    case "crt":
                        title_type = "C runtime";
                        url_title = cast(string)result.name;
                        url_code = cast(string)sformat(urlcodebuf, "/crt/%s#%s", result.name, result.origId);
                        break;
                    }
                    
                    buffer.put(`<h2 class="searchtitle">`);
                    buffer.writef(`<a href="%s">%s</a>`, url_code, result.origId);
                    buffer.put(`</h2>`);
                    
                    buffer.put(`<div>`);
                    buffer.put(title_type);
                    buffer.put(" - ");
                    buffer.put(result.name);
                    if (result.os)
                    {
                        buffer.put(" ");
                        putWindowsOS(buffer, result.os);
                    }
                    buffer.put(`</div>`);
                    
                    if (result.needle)
                    {
                        buffer.put(`<p>`);
                        if (result.preTruncated) buffer.put(`...`);
                        buffer.put(result.pre);
                        buffer.put(`<u>`);
                        buffer.put(result.needle);
                        buffer.put(`</u>`);
                        buffer.put(result.post);
                        if (result.postTruncated) buffer.put(`...`);
                        buffer.put(`</p>`);
                    }
                    
                    buffer.put(`</article>`);
                } // foreach results
            }
            else
            {
                buffer.put(`<p>No results found.</p>`);
            }
            
            prepareFooter(buffer);

            req.reply(200, buffer, "text/html");
            collectPeriodically();
        })
        .addRoute("GET", "/windows/header/:header", (ref HTTPRequest req)
        {
            string header = req.params["header"];
            if (header.length == 0)
                throw new HTTPServerException(HTTPStatus.badRequest);
            
            WindowsHeader winheader = databaseWindowsHeader( header );
            if (winheader.name == string.init)
                throw new HTTPServerException(HTTPStatus.notFound);

            size_t reserve = PAGE_MARKUP + winheader.description.length;
            foreach (ref sym; winheader.symbolics)
                reserve += sym.name.length + sym.key.length + sym.origId.length +
                    sym.message.length + ROW_MARKUP;

            HTTPReply buffer = HTTPReply.create(reserve);

            char[256] descbuf = void;
            const(char)[] description = winheader.description.length ?
                winheader.description :
                sformat(descbuf, "Error codes and symbolic names defined in the Windows header %s.",
                    winheader.name);

            char[256] titlebuf = void;
            char[256] canonbuf = void;
            prepareHeader(buffer, req,
                cast(string)sformat(titlebuf, "%s | OEDB", winheader.name),
                description,
                cast(string)sformat(canonbuf, "/windows/header/%s", winheader.key),
                ActiveTab.windows);

            buffer.writef(
                `<p class="breadcrumb"><a href="/windows/">Windows</a> / <a href="/windows/headers">Headers</a> / %s</p>`, winheader.key);
            buffer.writef(`<h1>%s</h1>`, winheader.name);
            buffer.writef(`<p>%s</p>`, winheader.description);
            // The one header with a listing of its own, since its codes are
            // documented at length and read better grouped than numbered
            if (winheader.key == "bugcodes.h")
                buffer.put(`<p><a href="/windows/bugcodes">Browse these by subsystem</a>, `~
                    `with the documented ones summarised.</p>`);
            buffer.put(`<h2>Associated Error Codes</h2>`);
            buffer.put(`<p>Below is a list of error codes found for this header.</p>`);
            putTableFilter(buffer, "codes", "Filter error codes");
            buffer.put(`<table id="codes">`);
            buffer.put(`<thead>`);
            buffer.put(`<tr><th>Symbolic</th><th>Value</th><th>Description</th></tr>`);
            buffer.put(`</thead>`);
            buffer.put(`<tbody>`);
            size_t count;
            char[32] codebuf = void;
            foreach (sym; winheader.symbolics)
            {
                ++count;
                buffer.put(`<tr>`);
                buffer.writef(
                    `<td><a href="/windows/error/%s">%s</a></td>`, sym.key, sym.name);
                buffer.writef(
                    `<td><a href="/windows/code/%s">%s</a></td>`,
                    sformatWindowsCodeURL(codebuf, sym.id), sym.origId);
                buffer.writef(`<td>%s</td>`, sym.message);
                buffer.put(`</tr>`);
            }
            buffer.put(`</tbody>`);
            buffer.put(`<tfoot>`);
            buffer.writef(`<tr><td colspan="3">%s %s</td></tr>`, count, plural(count,"entry","entries"));
            buffer.put(`</tfoot>`);
            buffer.put(`</table>`);
            
            prepareFooter(buffer, true);

            req.reply(200, buffer, "text/html");
            collectPeriodically();
        })
        .addRoute("GET", "/windows/module/:module", (ref HTTPRequest req)
        {
            string module_ = req.params["module"];
            if (module_ == null)
                throw new HTTPServerException(HTTPStatus.badRequest);
            
            WindowsModule mod = databaseWindowsModule(module_);
            if (mod.name == string.init)
                throw new HTTPServerException(HTTPStatus.notFound);

            size_t rowmarkup = ROW_MARKUP + releaseTagsMarkup();
            size_t reserve = PAGE_MARKUP + mod.description.length;
            foreach (ref err; mod.messages)
                reserve += err.message.length + rowmarkup;

            HTTPReply buffer = HTTPReply.create(reserve);

            char[256] descbuf = void;
            const(char)[] description = mod.description.length ?
                mod.description :
                sformat(descbuf, "Error codes and messages found in the Windows module %s.",
                    mod.name);

            char[256] titlebuf = void;
            char[256] canonbuf = void;
            prepareHeader(buffer, req,
                cast(string)sformat(titlebuf, "%s | OEDB", mod.name),
                description,
                cast(string)sformat(canonbuf, "/windows/module/%s", mod.name),
                ActiveTab.windows);
            
            buffer.writef(`<p class="breadcrumb"><a href="/windows/">Windows</a> / <a href="/windows/modules">Modules</a> / %s</p>`, mod.name);
            buffer.writef(`<h1>%s</h1>`, mod.name);
            buffer.writef(`<p>%s</p>`, mod.description);
            
            buffer.put(`<h2>Associated Error Codes</h2>`);
            buffer.put(`<p>Below lists error codes and symbolic names found for this module.</p>`);

            putTableFilter(buffer, "codes", "Filter error codes");
            buffer.put(`<table id="codes">`);
            buffer.put(`<thead><tr><th>Code</th><th>Found in</th><th>Description</th></tr></thead>`);
            buffer.put(`<tbody>`);
            size_t count;
            foreach (err; mod.messages)
            {
                ++count;

                char[32] buf = void, codebuf = void;
                // "shorten" the error code for readability, but not for the link
                buffer.writef(
                    `<tr>`~
                    `<td><a href="/windows/code/%s">%s</a></td>`~
                    `<td>`,
                    sformatWindowsCodeURL(codebuf, err.id),
                    sformatWindowsCode(buf, err.id)
                );
                putWindowsOS(buffer, err.os);
                buffer.writef(`</td><td>%s</td></tr>`, err.message);
            }
            buffer.put(`</tbody>`);
            buffer.put(`<tfoot>`);
            buffer.writef(`<tr><td colspan="3">%s %s</td></tr>`, count, plural(count,"entry","entries"));
            buffer.put(`</tfoot>`);
            buffer.put(`</table>`);
            
            prepareFooter(buffer, true);

            req.reply(200, buffer, "text/html");
            collectPeriodically();
        })
        .addRoute("GET", "/windows/code/:code", (ref HTTPRequest req)
        {
            string qcode = req.params["code"];
            if (qcode.length == 0)
                throw new HTTPServerException(HTTPStatus.badRequest);
            
            uint code = void;
            if (parseCode(qcode, code) == false)
                throw new HTTPServerException(HTTPStatus.badRequest);
            
            // Associated headers and modules
            SearchWindowsHeaderResult[] results_headers = searchWindowsHeadersByCode(code);
            SearchWindowsModuleResult[] results_modules = searchWindowsModulesByCode(code);
            Win32Result[] results_win32 = databaseWin32ByCode(code);
            WindowsDoc[] results_docs = databaseWindowsDocsByCode(code);
            
            // "Proper" code as if MS would print it I guess
            char[32] formalbuf = void;
            string formal = cast(string)sformat(formalbuf[], "0x%08x", code);

            size_t rowmarkup = ROW_MARKUP + releaseTagsMarkup();
            size_t reserve = PAGE_MARKUP;
            foreach (ref result; results_modules)
                reserve += result.module_.name.length + result.error.message.length + rowmarkup;
            foreach (ref result; results_headers)
                reserve += result.header.name.length + result.error.name.length +
                    result.error.message.length + ROW_MARKUP;
            foreach (ref Win32Result result; results_win32)
                reserve += result.doc.title.length + result.entry.name.length +
                    result.entry.description.length + ROW_MARKUP;
            foreach (ref WindowsDoc doc; results_docs)
                reserve += doc.name.length + doc.description.length + ROW_MARKUP;

            HTTPReply buffer = HTTPReply.create(reserve);

            // Counts rather than one of the messages: a bare code means different
            // things in every subsystem that returns it, so quoting the first
            // match would assert a meaning the page itself does not.
            char[256] descbuf = void;
            const(char)[] description = void;
            if (results_modules.length || results_headers.length)
                description = sformat(descbuf,
                    "Windows error code %s (%u) decoded as HRESULT and NTSTATUS, "~
                    "with the %u %s and %u %s defining it.",
                    formal, code,
                    results_modules.length, plural(results_modules.length, "module", "modules"),
                    results_headers.length, plural(results_headers.length, "header", "headers"));
            else if (results_docs.length || results_win32.length)
                description = sformat(descbuf,
                    "Windows error code %s (%u) decoded as HRESULT and NTSTATUS, "~
                    "with what the Microsoft documentation says about it.",
                    formal, code);
            else
                description = sformat(descbuf,
                    "Windows error code %s (%u) decoded as HRESULT and NTSTATUS. "~
                    "No module or header in the database carries it.",
                    formal, code);

            char[64] titlebuf = void;
            char[64] canonbuf = void;
            prepareHeader(buffer, req,
                cast(string)sformat(titlebuf, "%s | OEDB", formal),
                description,
                // Padded form: the same code is reachable as 5, 0x5 and 0x00000005
                cast(string)sformat(canonbuf, "/windows/code/%s", formal),
                ActiveTab.windows);
            
            buffer.writef(`<p class="breadcrumb"><a href="/windows/">Windows</a> / Code / %s</p>`, formal);
            buffer.writef(`<h1>%s</h1>`, formal);
            buffer.writef(`<p>Decimal: %u &middot; Signed: %d</p>`, code, cast(int)code);
            
            putWindowsCodeDecoding(buffer, code);

            // Most codes match a handful of entries, but the low numeric ones
            // collide across nearly every subsystem, so only offer the filter there.
            bool filter_mods = results_modules.length >= FILTER_MIN_ROWS;
            bool filter_headers = results_headers.length >= FILTER_MIN_ROWS;

            buffer.put(`<h2>Associated Modules</h2>`);
            if (filter_mods)
                putTableFilter(buffer, "modules", "Filter modules");
            buffer.put(`<table id="modules">`);
            buffer.put(`<thead><tr><th>Module</th><th>Found in</th><th>Description</th></tr></thead>`);
            buffer.put(`<tbody>`);
            size_t count_mods;
            foreach (ref result; results_modules)
            {
                ++count_mods;

                buffer.writef(
                    `<tr>`~
                    `<td><a href="/windows/module/%s">%s</a></td>`~
                    `<td>`,
                    result.module_.name, result.module_.name
                );
                putWindowsOS(buffer, result.error.os);
                buffer.writef(`</td><td>%s</td></tr>`, result.error.message);
            }
            buffer.put(`</tbody><tfoot>`);
            buffer.writef(`<tr><td colspan="3">%s %s</td></tr>`, count_mods, plural(count_mods,"entry","entries"));
            buffer.put(`</tfoot></table>`);

            buffer.put(`<h2>Associated Headers</h2>`);
            if (filter_headers)
                putTableFilter(buffer, "headers", "Filter headers");
            buffer.put(`<table id="headers">`);
            buffer.put(`<thead><tr><th>Header</th><th>Symbolic</th><th>Description</th></tr></thead>`);
            buffer.put(`<tbody>`);
            size_t count_headers;
            foreach (ref result; results_headers)
            {
                ++count_headers;
                
                with (result)
                buffer.writef(
                    `<tr>`~
                    `<td><a href="/windows/header/%s">%s</a></td>`~
                    `<td id="%s"><a href="/windows/error/%s">%s</a></td>`~
                    `<td>%s</td>`~
                    `</tr>`,
                    header.key, header.name,
                    error.name, error.key, error.name,
                    error.message
                );
            }
            buffer.put(`</tbody><tfoot>`);
            buffer.writef(`<tr><td colspan="3">%s %s</td></tr>`,
                count_headers, plural(count_headers,"entry","entries"));
            buffer.put(`</tfoot></table>`);

            // Bug checks documented since the header data was taken: the ones
            // bugcodes.h has are already a row in the table above.
            if (results_docs.length)
            {
                buffer.put(`<h2>Documented Bug Checks</h2>`);
                buffer.put(`<table>`);
                buffer.put(`<thead><tr><th>Symbolic</th><th>Abstract</th></tr></thead>`);
                buffer.put(`<tbody>`);
                foreach (ref WindowsDoc doc; results_docs)
                {
                    buffer.writef(
                        `<tr><td id="%s"><a href="/windows/error/%s">%s</a></td><td>`,
                        doc.name, doc.key, doc.name);
                    putText(buffer, doc.description);
                    buffer.put(`</td></tr>`);
                }
                buffer.put(`</tbody><tfoot>`);
                buffer.writef(`<tr><td colspan="2">%s %s</td></tr>`,
                    results_docs.length, plural(results_docs.length,"entry","entries"));
                buffer.put(`</tfoot></table>`);
            }

            // Only the names no header carries: anything else is already a row
            // in the table above, under the header that defines it.
            if (results_win32.length)
            {
                buffer.put(`<h2>Documented in Win32</h2>`);
                buffer.put(`<table>`);
                buffer.put(`<thead><tr><th>Listing</th><th>Symbolic</th><th>Description</th></tr></thead>`);
                buffer.put(`<tbody>`);
                foreach (ref Win32Result result; results_win32)
                {
                    buffer.writef(`<tr><td><a href="/windows/win32/%s">%s</a>`,
                        result.doc.key, result.doc.title);
                    if (result.doc.header.length)
                        buffer.writef(` (%s)`, result.doc.header);
                    buffer.writef(
                        `</td>`~
                        `<td id="%s"><a href="/windows/error/%s">%s</a></td>`~
                        `<td>`,
                        result.entry.name, result.entry.key, result.entry.name
                    );
                    putText(buffer, result.entry.description);
                    buffer.put(`</td></tr>`);
                }
                buffer.put(`</tbody><tfoot>`);
                buffer.writef(`<tr><td colspan="3">%s %s</td></tr>`,
                    results_win32.length, plural(results_win32.length,"entry","entries"));
                buffer.put(`</tfoot></table>`);
            }

            prepareFooter(buffer, filter_mods || filter_headers);

            req.reply(200, buffer, "text/html");
            collectPeriodically();
        })
        .addRoute("GET", "/windows/error/:symbol", (ref HTTPRequest req)
        {
            string qsymbol = req.params["symbol"];
            if (qsymbol.length == 0)
                throw new HTTPServerException(HTTPStatus.badRequest);
            
            char[256] symbolbuf = void;
            string symbolname = cast(string)toLowerBuf(symbolbuf, qsymbol);
            if (symbolname is null)
                throw new HTTPServerException(HTTPStatus.badRequest);

            WindowsHeader winheader = void;
            WindowsSymbolic winsymbol = databaseWindowsSymbolicByName(symbolname, winheader);
            WindowsDoc windoc = databaseWindowsDocByName(symbolname);
            Win32Result[] win32 = databaseWin32ByName(symbolname);

            if (winsymbol.name == string.init)
            {
                if (windoc.name == string.init && win32.length == 0)
                    throw new HTTPServerException(HTTPStatus.notFound);

                size_t docreserve = PAGE_MARKUP + windoc.html.length;
                foreach (ref Win32Result result; win32)
                    docreserve += result.entry.description.length + ROW_MARKUP;

                HTTPReply docbuffer = HTTPReply.create(docreserve);

                // The name is only in one of the two, except where a bug check
                // article and a listing happen to cover the same one
                string docname = windoc.name.length ? windoc.name : win32[0].entry.name;
                string dockey = windoc.name.length ? windoc.key : win32[0].entry.key;
                const(char)[] docdesc = windoc.name.length ?
                    windoc.description : win32[0].entry.description;

                char[256] doctitlebuf = void;
                char[256] doccanonbuf = void;
                prepareHeader(docbuffer, req,
                    cast(string)sformat(doctitlebuf, "%s | OEDB", docname),
                    docdesc,
                    cast(string)sformat(doccanonbuf, "/windows/error/%s", dockey),
                    ActiveTab.windows);

                if (windoc.name.length)
                {
                    pageWindowsDocSymbol(docbuffer, windoc);
                    putWin32Entries(docbuffer, win32);
                }
                else
                {
                    pageWin32Symbol(docbuffer, win32);
                }

                prepareFooter(docbuffer);

                req.reply(200, docbuffer, "text/html");
                collectPeriodically();
                return;
            }

            // Associated modules
            SearchWindowsModuleResult[] modules = searchWindowsModulesByCode(winsymbol.id);

            size_t rowmarkup = ROW_MARKUP + releaseTagsMarkup();
            size_t reserve = PAGE_MARKUP + winsymbol.message.length + windoc.html.length;
            foreach (ref mod; modules)
                reserve += mod.module_.name.length + mod.error.message.length + rowmarkup;
            foreach (ref Win32Result result; win32)
                reserve += result.entry.description.length + ROW_MARKUP;

            HTTPReply buffer = HTTPReply.create(reserve);

            char[512] descbuf = void;
            const(char)[] description = winsymbol.message.length ?
                sformat(descbuf, "%s (%s): %s",
                    winsymbol.name, winsymbol.origId, limit(winsymbol.message, 300)) :
                sformat(descbuf, "%s is Windows error code %s (%s).",
                    winsymbol.name, winsymbol.origId, winsymbol.decId);

            char[256] titlebuf = void;
            char[256] canonbuf = void;
            prepareHeader(buffer, req,
                cast(string)sformat(titlebuf, "%s | OEDB", winsymbol.name),
                description,
                cast(string)sformat(canonbuf, "/windows/error/%s", winsymbol.key),
                ActiveTab.windows);
            
            buffer.writef(
                `<p class="breadcrumb"">`~
                `<a href="/windows/">Windows</a> / `~
                `<a href="/windows/headers">Headers</a> / `~
                `<a href="/windows/header/%s">%s</a> / `~
                `%s`~
                `</p>`,
                winheader.name, winheader.name, winsymbol.name
            );
            buffer.writef(`<h1>%s</h1>`, winsymbol.name);
            char[32] codebuf = void;
            buffer.writef(`<p>Code: <a href="/windows/code/%s">%s</a> (%s)</p>`,
                sformatWindowsCodeURL(codebuf, winsymbol.id), winsymbol.origId, winsymbol.decId);
            
            putWindowsCodeDecoding(buffer, winsymbol.id);
            
            if (winsymbol.message.length)
            {
                buffer.writef(
                    `<h2>Abstract</h2>`~
                    `<p>%s</p>`,
                    winsymbol.message
                );
            }

            if (windoc.name.length)
                putWindowsDoc(buffer, windoc);

            putWin32Entries(buffer, win32);

            if (modules.length)
            {
                buffer.put(`<h2>Associated Modules</h2>`);
                buffer.put(`<table>`);
                buffer.put(`<thead><tr><th>Module</th><th>Code</th><th>Found in</th><th>Description</th></tr></thead>`);
                buffer.put(`<tbody>`);
                size_t count_mods;
                foreach (mod; modules)
                {
                    ++count_mods;

                    with (mod)
                    {
                        char[32] modcodebuf = void;
                        buffer.writef(
                            `<tr>`~
                            `<td><a href="/windows/module/%s">%s</a></td>`~
                            `<td><a href="/windows/code/%s">%s</a></td>`~
                            `<td>`,
                            module_.name, module_.name,
                            sformatWindowsCodeURL(modcodebuf, error.id), error.origId
                        );
                        putWindowsOS(buffer, error.os);
                        buffer.writef(`</td><td>%s</td></tr>`, error.message);
                    }
                }
                buffer.put(`</tbody><tfoot>`);
                buffer.writef(`<tr><td colspan="4">%s %s</td></tr>`, count_mods, plural(count_mods,"entry","entries"));
                buffer.put(`</tfoot></table>`);
            }
            
            prepareFooter(buffer);

            req.reply(200, buffer, "text/html");
            collectPeriodically();
        })
        //
        // pub content
        // remember, FS stuff in vibe-d ballooned memory usage in problematic ways
        //
        .addPubRoute("/favicon.png",    "image/png")
        .addPubRoute("/theme.js",       "text/javascript")
        .addPubRoute("/table.js",       "text/javascript")
        .addPubRoute("/search.js",      "text/javascript")
        .addPubRoute("/main.css",       "text/css")
        .addPubRoute("/chota.min.css",  "text/css")
        .addPubRoute("/humans.txt",     "text/plain")
        .addRobotsRoute()
        .addSitemapRoutes()
        .addAPIRoutes()
    ;
    
    if (all)
        http.start(port);
    else
        http.start("127.0.0.1", port);
    
    writeln("Listening on ", all ? "all addresses" : "127.0.0.1", ", port ", port);
    
    // NOTE: looping readln
    //       This caused a significant issue with OpenRC's start-stop-daemon.1
    //       when using command_background=true.
    //       This doesn't support "background" stuff. Instead, emulate being busy.
    import core.thread : Thread;
    import core.time : dur;
    while (true)
        Thread.sleep(dur!"seconds"(60));
}
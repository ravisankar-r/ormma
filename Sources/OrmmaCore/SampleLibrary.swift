import AppKit
import CoreGraphics
import Foundation

/// Creates a realistic, multi-format personal archive on disk so users can experience
/// Ormma's exact citations across Notes, PDFs, Emails, Saved Articles, and Transcripts
/// within seconds — all 100% locally generated.
public enum SampleLibraryGenerator {
    public static func defaultSampleDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("Ormma/Sample Library", isDirectory: true)
    }

    public static let suggestedQuestions: [String] = [
        "How much was the Kyoto ryokan deposit and when is the balance due?",
        "Why did we decide on SQLite WAL mode for local storage?",
        "What did Dr. Lin say about the espresso grind adjustment?",
        "What is the Wi-Fi password for the Lisbon apartment?"
    ]

    @discardableResult
    public static func createSampleLibrary(at directory: URL? = nil) throws -> URL {
        let root = directory ?? defaultSampleDirectory()
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        // 1. Markdown Note — Architecture & Decisions
        let archNote = """
        ---
        title: Local-First Storage Decisions
        ---

        # Local-First Storage Decisions

        ## Why SQLite WAL Mode
        After benchmarking three embedded storage engines on a 12-year personal archive, we decided on SQLite with WAL mode enabled because it lets the desktop app and the MCP command-line server read the exact same index concurrently without file locking errors.

        ## Chunking & Citation Anchors
        Every indexed passage keeps its structural anchor — page numbers for PDFs, line ranges for Markdown notes, sender and date for emails, and start–end timestamps for transcripts. We deliberately rejected opaque vector-only databases so that every answer can be audited in one click.

        ## Hardware Budget
        Full incremental re-indexing of 4,200 personal notes completed in 3.8 seconds on an Intel MacBook Pro with zero cloud API calls and a peak memory footprint of 114 MB.
        """
        try archNote.write(to: root.appendingPathComponent("Local-First-Decisions.md"), atomically: true, encoding: .utf8)

        // 2. Markdown Note — Home & Travel Packing
        let homeNote = """
        # House Maintenance & Studio Notes

        ## Boiler & Filter Schedule
        The studio air purifier uses HEPA-13 cartridges (Model AP-400) and should be replaced every 6 months — next replacement is due October 15, 2026.

        ## Backup Routine
        Time Machine backs up to the 4 TB Lacie SSD on the desk every Friday evening. Encrypted off-site cold snapshots live on a Samsung T7 stored at Mom's house in Kochi.
        """
        try homeNote.write(to: root.appendingPathComponent("House-Maintenance.md"), atomically: true, encoding: .utf8)

        // 3. Email (.eml) — Kyoto Trip Reservation
        let kyotoEmail = """
        From: Maya Nair <maya.nair@example.org>
        To: Tomas <tomas@example.org>
        Subject: Re: Kyoto Autumn Trip — Ryokan Confirmation
        Date: Tue, 14 Oct 2025 09:42:10 +0900
        Content-Type: text/plain; charset=utf-8

        Hi Tomas,

        Good news — Tawaraya Inn confirmed our two rooms in Higashiyama for November 12 to November 15.

        I paid the initial Kyoto ryokan deposit of ¥45,000 today by bank transfer. The remaining balance of ¥135,000 is due at check-in on November 12, and they only accept cash or Visa for the balance.

        Also remember dinner is served promptly at 6:30 PM on the first evening, so let's take the 2:10 PM Nozomi Shinkansen from Tokyo Station.

        Best,
        Maya
        """
        try kyotoEmail.write(to: root.appendingPathComponent("Kyoto-Ryokan-Confirmation.eml"), atomically: true, encoding: .utf8)

        // 4. Saved Web Article (.html) — Quiet Software Essay
        let articleHTML = """
        <!DOCTYPE html>
        <html lang="en">
        <head>
            <meta charset="utf-8">
            <title>Tools That Respect Your Attention</title>
        </head>
        <body>
            <nav><a href="/">Home</a> <a href="/archive">Archive</a></nav>
            <article>
                <h1>Tools That Respect Your Attention</h1>
                <p>The finest Mac software feels like a well-lit workbench: calm typography, predictable keyboard shortcuts, and zero notification badges begging for engagement.</p>
                <p>When personal knowledge tools move to the cloud behind recurring subscriptions, users subtly stop writing candid thoughts. Local-first software sold once restores ownership — your archive remains readable twenty years from now even if the vendor disappears.</p>
                <p>Trustworthy search systems follow a simple rule: show your work. A short answer linked directly to the exact paragraph beats a fluent essay with no verifiable source.</p>
            </article>
            <footer>Copyright 2025 Quiet Craft Press</footer>
        </body>
        </html>
        """
        try articleHTML.write(to: root.appendingPathComponent("Tools-That-Respect-Your-Attention.html"), atomically: true, encoding: .utf8)

        // 5. Meeting / Voice Transcript (.vtt) — Coffee & Product Chat
        let transcriptVTT = """
        WEBVTT

        00:00:08.000 --> 00:00:18.000
        Tomas: Thanks for jumping on, Dr. Lin. Before we talk about the roast curve, quick question on the new grinder dial.

        00:00:19.000 --> 00:00:34.000
        Dr. Lin: For the washed Ethiopian beans, tighten the espresso grind adjustment by two micro-clicks finer — from setting 14 down to 12 — and keep brew temperature steady at 93 degrees Celsius.

        00:00:35.000 --> 00:00:52.000
        Dr. Lin: That brings extraction time right into the 29-second window and removes the sour finish we noticed last Tuesday.

        00:01:02.000 --> 00:01:20.000
        Tomas: Got it, setting 12 at 93 degrees Celsius for 29 seconds. I will log that in the workshop notebook before Saturday's tasting.
        """
        try transcriptVTT.write(to: root.appendingPathComponent("Coffee-Dial-In-Call.vtt"), atomically: true, encoding: .utf8)

        // 6. Real Multi-Page PDF (generated cleanly via CoreGraphics)
        let pdfURL = root.appendingPathComponent("Annual-Health-and-Warranty-Binder.pdf")
        try generateSamplePDF(at: pdfURL)

        return root
    }

    private static func generateSamplePDF(at url: URL) throws {
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(url: url as CFURL),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, [
                kCGPDFContextTitle as String: "Annual Equipment & Studio Warranty Binder",
                kCGPDFContextAuthor as String: "Personal Archive"
              ] as CFDictionary) else {
            return
        }

        let pages: [(heading: String, body: String)] = [
            (
                "Page 1 — Studio Monitor & Audio Gear",
                """
                Studio Reference Equipment Summary (2025–2027)

                Apple Studio Display (27-inch 5K)
                Purchase Date: March 18, 2025
                AppleCare+ Coverage: Active through March 18, 2028 (Policy #AC-9941-2025).
                Calibration Note: Standard P3-600 nits preset kept at 55% brightness for warm paper contrast during evening reading sessions.

                Sennheiser HD 650 Headphones
                Purchase Date: January 9, 2024
                Ear pad replacement interval: Every 18 months using genuine velour cushions.
                """
            ),
            (
                "Page 2 — Solar Inverter & Home Battery Warranty",
                """
                Rooftop Solar & Home Battery Service Record

                Inverter Model: Fronius Primo 5.0-1
                Installer: Suncrest Energy Partners (Service Desk: +1-503-555-0194)
                Warranty Coverage: 10-year manufacturer warranty valid until June 30, 2034.

                Annual Inspection Checklist:
                1. Clear autumn leaves from the south-facing panel gutters every November.
                2. Verify battery reserve floor stays set at 20% for winter storm outages.
                3. Export inverter telemetry CSV once per quarter into the local Archive folder.
                """
            )
        ]

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 18, weight: .semibold),
            .foregroundColor: NSColor.black
        ]
        let bodyAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont(name: "Georgia", size: 12) ?? NSFont.systemFont(ofSize: 12),
            .foregroundColor: NSColor(white: 0.15, alpha: 1.0)
        ]

        for page in pages {
            context.beginPDFPage(nil)
            NSGraphicsContext.saveGraphicsState()
            let nsContext = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.current = nsContext

            let titleRect = CGRect(x: 54, y: 700, width: 504, height: 36)
            NSString(string: page.heading).draw(in: titleRect, withAttributes: titleAttrs)

            let bodyRect = CGRect(x: 54, y: 120, width: 504, height: 550)
            NSString(string: page.body).draw(in: bodyRect, withAttributes: bodyAttrs)

            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }

        context.closePDF()
    }
}

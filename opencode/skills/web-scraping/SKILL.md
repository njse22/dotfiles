---
name: web-scraping
description: "Use when building web scrapers or crawlers — checking for official APIs/feeds and hidden JSON endpoints, httpx/requests + selectolax/BeautifulSoup vs Playwright for JS-rendered pages, robust selectors, pagination and crawling, concurrency limits and backoff, caching, robots.txt and terms of service, data validation, and incremental scraping."
license: MIT
---

# Web Scraping

## When to Use This Skill
- Collecting public data with no API
- Monitoring prices, listings, or content changes
- A scraper that keeps breaking

## Before scraping
1. Use the virtual python environment /home/njse22/.venv/ai `source /home/njse22/.venv/ai/bin/activate`
2. Install any dependency you need
3. Look for an official API, RSS/Atom feed, sitemap, or data export.
4. Check the site's terms and `robots.txt`; respect them. Don't scrape personal data or content behind logins without permission.
5. Open DevTools → Network: many "dynamic" pages load JSON from an endpoint you can call directly.

## Static HTML
```python
import httpx
from selectolax.parser import HTMLParser

client = httpx.Client(
    headers={"User-Agent": "AcmeResearchBot/1.0 (+https://acme.example/bot)"},
    timeout=20, follow_redirects=True,
)

def parse_list(html):
    tree = HTMLParser(html)
    for card in tree.css("article.product"):
        yield {
            "name": card.css_first("h2").text(strip=True),
            "price": card.css_first("[data-price]").attributes.get("data-price"),
            "url": card.css_first("a").attributes["href"],
        }
    nxt = tree.css_first("a[rel=next]")
    return nxt.attributes["href"] if nxt else None
```

## JavaScript-rendered pages
```python
from playwright.sync_api import sync_playwright
with sync_playwright() as p:
    page = p.chromium.launch().new_page()
    page.goto(url, wait_until="domcontentloaded")
    page.wait_for_selector("article.product")
    html = page.content()
```
Browsers are 10–100× more expensive; use them only when needed, and block images/fonts to save bandwidth.

## Robust selectors
- Prefer stable hooks: `data-*` attributes, semantic tags, JSON-LD (`<script type="application/ld+json">`), microdata.
- Avoid auto-generated class names and deep positional paths.
- Validate each record (required fields present, price parses) and alert when the failure rate jumps — that means the layout changed.

## Politeness and reliability
- Low concurrency per domain (1–2 requests/sec unless allowed more), random small delays.
- Retry 429/5xx with exponential backoff; honour `Retry-After`.
- Cache responses during development; use `ETag`/`If-Modified-Since` for re-crawls.
- Identify your bot honestly in the User-Agent with contact info.

## Storage and incremental runs
- Store raw HTML/JSON for reprocessing plus parsed records with `scraped_at`.
- Dedupe by canonical URL or item id; only fetch changed pages.
- Frameworks like Scrapy handle scheduling, throttling (`AUTOTHROTTLE`), and pipelines for larger crawls.

## Rules
- Don't bypass CAPTCHAs, paywalls, or access controls.
- Comply with copyright and data protection laws for what you store and publish.

document.addEventListener("htmx:beforeRequest", (event) => {
    const target = event.detail.target;
    if (target instanceof HTMLElement) {
        target.classList.add("is-updating");
    }
});

document.addEventListener("htmx:afterSwap", (event) => {
    const target = event.detail.target;
    if (target instanceof HTMLElement) {
        target.classList.remove("is-updating");
    }
});

/*
    Local time. The server renders `<time data-local datetime="…Z">` with a UTC fallback, since
    it cannot know the viewer's zone; this rewrites each one in the browser's own, naming the
    zone for clock times so "19:42" is never mistaken for local. Calendar dates a library gives
    (due, pick up by) are not instants and are deliberately not marked.
*/
(() => {
    const formats = {
        clock: { weekday: "short", hour: "numeric", minute: "2-digit", timeZoneName: "short" },
        day: { weekday: "short", day: "numeric", month: "short" },
    };

    let zone = "";
    try {
        zone = Intl.DateTimeFormat().resolvedOptions().timeZone ?? "";
    } catch (error) {
        /* Without Intl the server's UTC text stays, and says so. */
        return;
    }

    const localize = (root) => {
        for (const element of root.querySelectorAll("time[data-local]")) {
            const options = formats[element.dataset.local];
            const when = new Date(element.getAttribute("datetime"));

            if (!options || Number.isNaN(when.getTime())) {
                continue;
            }

            element.textContent = new Intl.DateTimeFormat(undefined, options).format(when);
            element.title = zone ? `Your local time (${zone})` : "Your local time";
        }
    };

    localize(document);
    document.addEventListener("htmx:afterSwap", (event) => {
        if (event.detail.target instanceof Element) {
            localize(event.detail.target);
        }
    });
})();

/*
    The theme control. `theme.js` has already applied the stored preference by the time this
    runs; this only handles changing it.

    "Auto" is the absence of the attribute rather than a third stored value, so a person who
    picks auto goes back to following their OS for good, including when it changes at dusk.
*/
(() => {
    const root = document.documentElement;
    const seg = document.querySelector("[data-theme-seg]");

    if (!seg) {
        return;
    }

    const store = (choice) => {
        try {
            if (choice === "auto") {
                localStorage.removeItem("bindery-theme");
            } else {
                localStorage.setItem("bindery-theme", choice);
            }
        } catch (error) {
            /* Preference is not persisted; the current page still honours it. */
        }
    };

    const announce = () => {
        for (const button of seg.querySelectorAll("[data-theme-set]")) {
            const active = (root.getAttribute("data-theme") ?? "auto") === button.dataset.themeSet;
            button.setAttribute("aria-checked", String(active));
        }
    };

    seg.addEventListener("click", (event) => {
        const button = event.target.closest("[data-theme-set]");
        if (!button) {
            return;
        }

        const choice = button.dataset.themeSet;

        if (choice === "auto") {
            root.removeAttribute("data-theme");
        } else {
            root.setAttribute("data-theme", choice);
        }

        store(choice);
        announce();
    });

    announce();
})();

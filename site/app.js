(() => {
  "use strict";

  // 1. Accessible ARIA tablists (click + arrow/Home/End navigation)
  function initTabs() {
    const groups = document.querySelectorAll("[data-tabs]");
    groups.forEach((group) => {
      const tabs = Array.from(group.querySelectorAll('[role="tab"]'));
      const panels = Array.from(group.querySelectorAll('[role="tabpanel"]'));
      if (!tabs.length) return;

      function activate(targetTab, shouldFocus) {
        tabs.forEach((tab) => {
          const selected = tab === targetTab;
          tab.setAttribute("aria-selected", selected ? "true" : "false");
          tab.tabIndex = selected ? 0 : -1;
        });
        const panelId = targetTab.getAttribute("aria-controls");
        panels.forEach((panel) => {
          panel.hidden = panel.id !== panelId;
        });
        if (shouldFocus) targetTab.focus();
      }

      tabs.forEach((tab, index) => {
        tab.addEventListener("click", () => activate(tab, false));
        tab.addEventListener("keydown", (event) => {
          let nextIndex = null;
          if (event.key === "ArrowRight") nextIndex = (index + 1) % tabs.length;
          else if (event.key === "ArrowLeft") nextIndex = (index - 1 + tabs.length) % tabs.length;
          else if (event.key === "Home") nextIndex = 0;
          else if (event.key === "End") nextIndex = tabs.length - 1;
          if (nextIndex !== null) {
            event.preventDefault();
            activate(tabs[nextIndex], true);
          }
        });
      });
    });
  }

  // 2. Copy-to-clipboard buttons with live status feedback
  function copyText(text) {
    if (navigator.clipboard && window.isSecureContext) {
      return navigator.clipboard.writeText(text);
    }
    return new Promise((resolve, reject) => {
      const area = document.createElement("textarea");
      area.value = text;
      area.setAttribute("readonly", "");
      area.style.position = "fixed";
      area.style.opacity = "0";
      document.body.appendChild(area);
      area.select();
      try {
        const ok = document.execCommand("copy");
        document.body.removeChild(area);
        if (ok) resolve();
        else reject(new Error("Copy command failed"));
      } catch (err) {
        document.body.removeChild(area);
        reject(err);
      }
    });
  }

  function initCopyButtons() {
    const live = document.getElementById("copy-status");
    const buttons = document.querySelectorAll("[data-copy-target]");
    buttons.forEach((button) => {
      let timerId = null;
      button.addEventListener("click", () => {
        const targetId = button.getAttribute("data-copy-target");
        const codeEl = targetId ? document.getElementById(targetId) : null;
        if (!codeEl) return;
        const text = codeEl.textContent || "";
        copyText(text.trim())
          .then(() => {
            const original = button.getAttribute("data-label") || "Copy";
            button.textContent = "Copied";
            button.classList.add("copied");
            if (live) live.textContent = "Snippet copied to clipboard.";
            if (timerId) clearTimeout(timerId);
            timerId = setTimeout(() => {
              button.textContent = original;
              button.classList.remove("copied");
            }, 1600);
          })
          .catch(() => {
            button.textContent = "Select & Copy";
          });
      });
    });
  }

  // 3. Active navigation link tracking via IntersectionObserver
  function initScrollSpy() {
    const navLinks = Array.from(document.querySelectorAll(".nav-links a[href^='#']"));
    const sections = navLinks
      .map((link) => document.querySelector(link.getAttribute("href")))
      .filter(Boolean);
    if (!sections.length || typeof IntersectionObserver === "undefined") return;

    const byId = new Map(navLinks.map((link) => [link.getAttribute("href").slice(1), link]));
    const observer = new IntersectionObserver(
      (entries) => {
        entries.forEach((entry) => {
          if (!entry.isIntersecting) return;
          navLinks.forEach((link) => {
            link.classList.remove("active");
          });
          const active = byId.get(entry.target.id);
          if (active) active.classList.add("active");
        });
      },
      { rootMargin: "-20% 0px -65% 0px", threshold: 0.01 }
    );
    sections.forEach((section) => {
      observer.observe(section);
    });
  }

  // 4. Mobile menu toggle
  function initMobileNav() {
    const toggle = document.getElementById("menu-toggle");
    const nav = document.getElementById("primary-nav");
    if (!toggle || !nav) return;

    function setOpen(open) {
      nav.classList.toggle("open", open);
      toggle.setAttribute("aria-expanded", open ? "true" : "false");
    }

    toggle.addEventListener("click", () => {
      setOpen(!nav.classList.contains("open"));
    });

    nav.querySelectorAll("a").forEach((link) => {
      link.addEventListener("click", () => setOpen(false));
    });

    document.addEventListener("keydown", (event) => {
      if (event.key === "Escape" && nav.classList.contains("open")) {
        setOpen(false);
        toggle.focus();
      }
    });
  }

  initTabs();
  initCopyButtons();
  initScrollSpy();
  initMobileNav();
})();

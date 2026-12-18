const el = id => document.getElementById(id);

const rooms = {
  weekend: [
    'Can we get ramen before the show at that place Sam texted me?',
    ['Hermie', 'assets/hermie.webp', 'Found it in Messages on your Mac. Kiri Ramen is a six-minute walk from the arena.'],
    ['Daily', 'assets/daily.png', 'You’re free after 5. Doors open at 7.'],
    ['Alfred', 'assets/wedge.webp', 'A table for two just opened up at 5:30. Want me to book it?'],
  ],
  books: [
    'Where did we stop in Project Hail Mary? Give me a question for book club. No spoilers!',
    ['Books', 'assets/tablet.webp', 'Your notes say chapter 8. Here’s one for the group.'],
    ['Books', 'assets/tablet.webp', 'If you woke up on that ship, what’s the first experiment you’d run?'],
    ['Daily', 'assets/daily.png', 'Book club is Thursday at 7. I can remind you on the way home.'],
  ],
};

function showRoom(button) {
  const key = button.dataset.room;
  document.querySelectorAll('[data-room]').forEach(b => b.setAttribute('aria-pressed', b.dataset.room === key));
  el('titlebar').innerHTML = button.innerHTML;
  el('placeholder').textContent = 'Message ' + button.textContent;
  const [question, ...responses] = rooms[key];
  el('log').innerHTML =
    '<div class="out">' + question + '</div>' +
    responses.map(([name, src, text]) =>
      '<div><div class="author"><img src="' + src + '" alt="">' + name + '</div><div class="incoming">' + text + '</div></div>'
    ).join('');
}

document.querySelectorAll('[data-room]').forEach(button => { button.onclick = () => showRoom(button); });
showRoom(document.querySelector('[data-room]'));

el('purchase').onclick = function () {
  const purchased = this.getAttribute('aria-pressed') !== 'true';
  this.setAttribute('aria-pressed', purchased);
  this.textContent = purchased ? 'Purchased' : 'Purchase';
};

el('take').onclick = () => {
  const active = el('take').textContent === 'Take over';
  el('take').textContent = active ? 'Hand back' : 'Take over';
  el('who').textContent = active ? 'You’re in control' : 'Live browser';
  el('note').textContent = active ? 'Alfred is waiting for you.' : 'Checking the final price…';
  document.querySelector('.spinner').style.display = active ? 'none' : 'flex';
  document.querySelector('.caption time').hidden = active;
};

const faces = document.querySelectorAll('[data-tint]');
const colors = document.querySelectorAll('.colors button');
function selectOption(options, chosen) {
  options.forEach(option => option.setAttribute('aria-pressed', option === chosen));
  const face = document.querySelector('.faces [aria-pressed=true]');
  // Match the swatch while keeping the eyes white and the original shading intact.
  const base = face.dataset.tint.split(',').map(Number);
  const swatch = document.querySelector('.colors [aria-pressed=true]').style.getPropertyValue('--paint');
  const high = base.indexOf(Math.max(...base));
  const low = base.indexOf(Math.min(...base));
  const matrix = swatch.match(/[a-f0-9]{2}/gi).flatMap(hex => {
    const row = [0, 0, 0, 0, 0];
    row[high] = (parseInt(hex, 16) - base[low]) / (base[high] - base[low]);
    row[low] = 1 - row[high];
    return row;
  });
  el('paint').setAttribute('values', matrix.concat([0, 0, 0, 1, 0]).join(' '));
}
faces.forEach(face => { face.onclick = () => selectOption(faces, face); });
colors.forEach(color => { color.onclick = () => selectOption(colors, color); });

document.querySelectorAll('.wave').forEach(wave => {
  wave.innerHTML = [0.4, 0.8, 0.55, 1.2, 2.2, 1.4, 0.8, 1.7, 3.1, 2.35, 1.25, 0.65, 1.5, 2.1, 0.85]
    .map((h, i) => '<i style="--size:' + h + 'em;--delay:-' + (i * 137) + 'ms"></i>')
    .join('');
});

const talk = el('talk');
const voice = document.querySelector('.voice');
let reset;
function startSample() {
  clearTimeout(reset);
  voice.classList.add('active');
  el('transcript').textContent = '“Yes, book that table…”';
}
function endSample(cancel = false) {
  if (!voice.classList.contains('active')) return;
  voice.classList.remove('active');
  const idle = () => { el('transcript').textContent = 'Hold to talk'; };
  if (cancel) return idle();
  el('transcript').textContent = '“Yes, book that table for two.”';
  reset = setTimeout(idle, 3000);
}
talk.onpointerdown = e => {
  if (e.button !== 0) return;
  talk.setPointerCapture(e.pointerId);
  startSample();
};
talk.onpointerup = () => endSample();
talk.onpointercancel = talk.onblur = () => endSample(true);
talk.onkeydown = e => {
  if (e.key === ' ' || e.key === 'Enter') {
    e.preventDefault();
    if (!e.repeat) startSample();
  }
};
talk.onkeyup = e => { if (e.key === ' ' || e.key === 'Enter') endSample(); };
talk.onclick = e => { if (e.detail === 0) { startSample(); endSample(); } };

// Platform-aware hero CTA + TestFlight / Waitlist dialogs
const isiOS = /iPad|iPhone|iPod/.test(navigator.userAgent)
  || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
const heroActions = el('hero-actions');
const ctaMac = el('cta-mac');
let ctaIOS = el('cta-ios');
const waitlistDialog = el('waitlist-dialog');
const qrDialog = el('qr-dialog');

function openDialog(dialog) {
  if (dialog && typeof dialog.showModal === 'function') dialog.showModal();
}
document.querySelectorAll('dialog.sheet').forEach(dialog => {
  dialog.addEventListener('click', e => {
    if (e.target === dialog) dialog.close();
  });
});
document.querySelectorAll('[data-close-dialog]').forEach(btn => {
  btn.addEventListener('click', () => {
    const dialog = btn.closest('dialog');
    if (dialog) dialog.close();
  });
});

function promoteIOSCTA() {
  if (!isiOS || !ctaIOS || !ctaMac) return;
  ctaIOS.classList.remove('secondary');
  ctaMac.classList.add('secondary');
  heroActions.prepend(ctaIOS);
}

const invite = typeof testFlight === 'object' && testFlight;
const hasPublicBeta = invite
  && /^https:\/\/testflight\.apple\.com\/join\/[A-Za-z0-9]+$/.test(invite.url)
  && typeof invite.qr === 'string'
  && invite.qr.startsWith('data:image/png;base64,');

if (hasPublicBeta) {
  el('qr-code').src = invite.qr;
  el('qr-link').href = invite.url;
  el('beta-note').textContent = 'Available on Mac, iPhone, and iPad';

  const link = document.createElement('a');
  link.id = 'cta-ios';
  link.className = 'action secondary';
  link.href = invite.url;
  link.innerHTML = isiOS
    ? '<svg aria-hidden="true"><use href="#apple"/></svg><span>Join TestFlight</span>'
    : '<svg aria-hidden="true"><use href="#qr"/></svg><span>iPhone &amp; iPad beta</span>';
  if (!isiOS) {
    link.setAttribute('aria-haspopup', 'dialog');
    link.addEventListener('click', e => {
      if (e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return;
      e.preventDefault();
      openDialog(qrDialog);
    });
  }
  ctaIOS.replaceWith(link);
  ctaIOS = link;

  const faqCopy = el('beta-faq-copy');
  faqCopy.innerHTML = '';
  faqCopy.append('Both apps are available in ');
  const faqLink = document.createElement('a');
  faqLink.href = invite.url;
  faqLink.textContent = 'public TestFlight';
  faqCopy.append(faqLink, '. Your chats and Spaces stay in sync across iPhone, iPad and Mac.');
  promoteIOSCTA();
} else {
  const openWaitlist = () => {
    el('waitlist-status').textContent = '';
    el('waitlist-form-wrap').hidden = false;
    el('waitlist-done').hidden = true;
    openDialog(waitlistDialog);
    requestAnimationFrame(() => el('waitlist-email').focus());
  };
  document.querySelectorAll('[data-open-waitlist]').forEach(btn => {
    btn.addEventListener('click', openWaitlist);
  });
  promoteIOSCTA();
}

const form = el('waitlist-form');
form.addEventListener('submit', async e => {
  e.preventDefault();
  const status = el('waitlist-status');
  const submit = el('waitlist-submit');
  const emailInput = el('waitlist-email');
  const email = emailInput.value.trim();
  const website = form.elements.website.value;

  if (!email || !/^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(email)) {
    status.textContent = 'Please enter a valid email address.';
    emailInput.focus();
    return;
  }

  status.textContent = '';
  submit.disabled = true;
  submit.textContent = 'Saving…';

  try {
    const res = await fetch('/api/waitlist', {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ email, website }),
    });
    const data = await res.json().catch(() => ({}));
    if (!res.ok || !data.ok) {
      status.textContent = data.error || 'Could not save your email. Please try again.';
      return;
    }
    el('waitlist-done-title').textContent = data.already ? 'You’re already on the list.' : 'You’re on the list.';
    el('waitlist-done-email').textContent = email.toLowerCase();
    el('waitlist-form-wrap').hidden = true;
    el('waitlist-done').hidden = false;
    form.reset();
  } catch {
    status.textContent = 'Network error. Please try again.';
  } finally {
    submit.disabled = false;
    submit.textContent = 'Notify me';
  }
});

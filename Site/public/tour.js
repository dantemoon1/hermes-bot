const choices = document.querySelector('.choices');
const preview = document.querySelector('.window');
const shot = document.getElementById('screen');
const dialog = document.querySelector('dialog');
const zoom = dialog.querySelector('.zoom');
const descriptions = {
  bot: shot.alt,
  details: 'The Trips details pane with its personality, model and reasoning level.',
  group: 'Garden and Trips coordinate watering and departure times in Weekend plans.',
  chats: 'An ordinary chat about a release checklist, with pinned and recent conversations in the sidebar.',
};

choices.hidden = false;
choices.addEventListener('click', event => {
  const next = event.target.closest('button');
  if (!next) return;
  const name = next.dataset.image;
  for (const button of choices.children) {
    button.setAttribute('aria-pressed', button === next);
    document.getElementById(button.dataset.image).hidden = button !== next;
  }
  preview.href = shot.src = 'assets/' + name + '.webp';
  shot.alt = descriptions[name];
});

preview.addEventListener('click', event => {
  if (!dialog.showModal || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
  event.preventDefault();
  // On a phone only part of the window fits. Keep the tapped detail in view.
  const bounds = shot.getBoundingClientRect();
  const focus = event.detail ? (event.clientX - bounds.left) / bounds.width : 0;
  const enlarged = shot.cloneNode();
  enlarged.removeAttribute('id');
  zoom.replaceChildren(enlarged);
  dialog.showModal();
  zoom.scrollTo(focus * zoom.scrollWidth - zoom.clientWidth / 2, 0);
});

dialog.addEventListener('click', event => {
  if (event.target === dialog) dialog.close();
});

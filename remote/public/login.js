const form = document.querySelector('#loginForm');
const error = document.querySelector('#loginError');
form.addEventListener('submit', async event => {
  event.preventDefault();
  const button = form.querySelector('button');
  button.disabled = true;
  error.hidden = true;
  try {
    const response = await fetch('/login', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ password: document.querySelector('#password').value }),
    });
    if (response.ok) {
      location.href = '/';
      return;
    }
    const body = await response.json().catch(() => ({}));
    error.textContent = body.error || 'Không đăng nhập được.';
    error.hidden = false;
  } finally {
    button.disabled = false;
  }
});

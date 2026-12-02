'use strict';

document.documentElement.classList.add('js');

const menuToggle = document.querySelector('.menu-toggle');
const navigation = document.querySelector('#navegacion');
const mobileViewport = window.matchMedia('(max-width: 900px)');
menuToggle.hidden = false;

function closeMenu({ restoreFocus = false } = {}) {
  navigation.classList.remove('is-open');
  menuToggle.setAttribute('aria-expanded', 'false');
  menuToggle.setAttribute('aria-label', 'Abrir menú');
  if (restoreFocus) menuToggle.focus();
}

menuToggle.addEventListener('click', () => {
  const isOpen = menuToggle.getAttribute('aria-expanded') !== 'true';
  navigation.classList.toggle('is-open', isOpen);
  menuToggle.setAttribute('aria-expanded', String(isOpen));
  menuToggle.setAttribute('aria-label', isOpen ? 'Cerrar menú' : 'Abrir menú');
});
navigation.addEventListener('click', (event) => {
  if (event.target.closest('a')) closeMenu();
});
document.addEventListener('keydown', (event) => {
  if (event.key === 'Escape' && menuToggle.getAttribute('aria-expanded') === 'true') {
    closeMenu({ restoreFocus: true });
  }
});
document.addEventListener('click', (event) => {
  if (!event.target.closest('.site-header')) closeMenu();
});
document.addEventListener('focusin', (event) => {
  if (!event.target.closest('.site-header')) closeMenu();
});
mobileViewport.addEventListener('change', () => closeMenu());

const scenarios = Object.freeze({
  faltante: { count: 117, title: '3 bovinos menos de lo esperado', description: 'Revisa el predio y las condiciones del conteo antes de ajustar tus existencias.', success: false },
  coincide: { count: 120, title: 'Sin diferencia frente a lo declarado', description: 'El resultado coincide con las existencias del ejemplo. Un conteo visual no certifica la identidad de cada animal.', success: true },
  excedente: { count: 124, title: '4 bovinos más de lo esperado', description: 'Revisa posibles ingresos sin registrar y las condiciones del conteo antes de ajustar tus existencias.', success: false }
});
document.querySelector('#scenario').addEventListener('change', (event) => {
  const scenario = scenarios[event.target.value];
  if (!scenario) return;
  document.querySelector('#detected-count').textContent = scenario.count;
  document.querySelector('#difference-title').textContent = scenario.title;
  document.querySelector('#difference-description').textContent = scenario.description;
  document.querySelector('#difference-symbol').textContent = scenario.success ? '=' : '!';
  document.querySelector('#difference-state').className = `difference-state ${scenario.success ? 'is-success' : 'is-warning'}`;
});

const screens = Object.freeze({
  predios: { source: 'assets/images/app-predios.webp', alt: 'Captura de prueba de la app Android: predios de una finca con existencias declaradas' },
  conteo: { source: 'assets/images/app-conteo.webp', alt: 'Captura de prueba de la app Android: sesión de conteo en progreso con datos de ejemplo' },
  movimientos: { source: 'assets/images/app-movimientos.webp', alt: 'Captura de prueba de la app Android: registro de traslado de ganado general a engorda' }
});
const appScreen = document.querySelector('#app-screen');
document.querySelectorAll('.screen-button').forEach((button) => {
  button.addEventListener('click', () => {
    const screen = screens[button.dataset.screen];
    if (!screen) return;
    appScreen.src = screen.source;
    appScreen.alt = screen.alt;
    document.querySelectorAll('.screen-button').forEach((item) => {
      const active = item === button;
      item.classList.toggle('active', active);
      item.setAttribute('aria-pressed', String(active));
    });
  });
});

document.querySelector('#year').textContent = new Date().getFullYear();

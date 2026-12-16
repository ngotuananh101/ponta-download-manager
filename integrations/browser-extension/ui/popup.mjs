import {createApp} from 'vue';
import PopupPage from './PopupPage.vue';
import './theme.css';
import './popup.css';

createApp(PopupPage, {chromeApi: globalThis.chrome}).mount('#app');

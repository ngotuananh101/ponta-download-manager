import {createApp} from 'vue';
import SettingsPage from './SettingsPage.vue';
import './theme.css';

createApp(SettingsPage, {chromeApi: globalThis.chrome}).mount('#app');

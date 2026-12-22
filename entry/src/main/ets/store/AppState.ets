import { SessionSnapshot } from '../domain/session/SessionTypes';

export enum AppRoute {
  WORKBENCH = 'workbench',
  ARCHIVES = 'archives',
  TRAINING = 'training',
  EDITOR = 'editor',
  SETTINGS = 'settings',
  ABOUT = 'about'
}

export interface AppState {
  selectedRoute: AppRoute;
  session: SessionSnapshot;
  dirty: boolean;
}

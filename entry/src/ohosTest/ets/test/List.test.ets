import abilityTest from './Ability.test';
import audioPipelineTest from '../../../test/AudioPipeline.test';
import archiveDeletionRecoveryTest from './ArchiveDeletionRecovery.test';
import storageCapacityDeviceTest from './StorageCapacityDevice.test';

export default function testsuite() {
  abilityTest();
  audioPipelineTest();
  archiveDeletionRecoveryTest();
  storageCapacityDeviceTest();
}

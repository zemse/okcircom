pragma circom 2.1.5;

include "../semaphore/packages/circuits/src/semaphore.circom";

component main {public [message, scope]} = Semaphore(10);

pragma circom 2.2.0;
include "lib.circom";
bus B() {
    signal b;
    assert(1);
}
template T() {
    signal input x;
}
component main = T();

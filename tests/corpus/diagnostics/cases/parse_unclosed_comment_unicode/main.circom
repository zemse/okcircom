pragma circom 2.0.0;
// ééé
template A() {
    signal input a;
    signal output b;
    b <== a;
}
/* é never closed
component main = A();

pragma circom 2.0.0;
template A() {
    signal input a;
    signal output b;
    a <== ;
    b <== * a;
    b <== a;
}
component main = A();

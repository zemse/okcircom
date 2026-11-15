pragma circom 2.0.0;
template A() {
    signal input a
    signal output b;
    b <== ;
    var x = 1
    x;
    ++x;
    b <== a
}
component main = A();

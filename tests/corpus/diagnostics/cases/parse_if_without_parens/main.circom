pragma circom 2.0.0;
template A() {
    signal input a;
    var x = 0;
    if x > 0 { x = 1; }
}
component main = A();

pragma circom 2.2.3;
function F() {
    w += 2;
    return 1;
}
template T() {
    signal input x;
    var k = F();
}
component main = T();
